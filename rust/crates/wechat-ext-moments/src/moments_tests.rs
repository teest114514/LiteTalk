use super::*;

use crate::moments_account_tests::fixture_state;
const PROFILE: &str = r#"{"snsAdRequestDataType":1}"#;

#[test]
fn first_page_extends_only_the_upstream_profile_field() {
    let state = fixture_state();
    let upstream = wechat_protocol::moments::timeline_request(
        &state,
        &wechat_protocol::moments::TimelineRequest {
            network_type: 1,
            ..Default::default()
        },
    )
    .unwrap();
    let body = timeline_request(&state, &TimelineCursor::default(), PROFILE).unwrap();
    assert_eq!(
        body.strip_prefix(upstream.as_slice()).unwrap(),
        p::bytes(20, &p::buffer(PROFILE.as_bytes()))
    );
    let fields = p::decode(&body).unwrap();
    assert_eq!(fields.iter().filter(|field| field.number == 20).count(), 1);
    assert_eq!(p::scalar(&fields, 8).unwrap(), 1);
    for number in [3, 4, 5, 6, 11, 13, 14, 15, 16] {
        assert_eq!(p::scalar(&fields, number).unwrap(), 0);
    }
}

#[test]
fn first_page_keeps_inner_buffers_utf8_and_source_inputs() {
    let json = r#" {"snsAdRequestDataType":1,"label":"中文"} "#;
    let input = TimelineCursor {
        md5: "same-account-cache".into(),
        session: vec![255, 0, 128],
        secondary_session: vec![8, 1, 18, 0],
        ..Default::default()
    };
    let fields = p::decode(&timeline_request(&fixture_state(), &input, json).unwrap()).unwrap();
    assert_eq!(p::data(&fields, 2).unwrap(), b"same-account-cache");
    for (number, bytes) in [
        (7, input.session.as_slice()),
        (20, json.as_bytes()),
        (29, input.secondary_session.as_slice()),
    ] {
        assert_eq!(
            p::unbuffer(p::data(&fields, number).unwrap()).unwrap(),
            bytes
        );
    }
}

#[test]
fn first_page_rejects_unbound_filter_and_oversized_hash() {
    let mut cursor = TimelineCursor {
        filter_id: 1,
        ..Default::default()
    };
    assert!(timeline_request(&fixture_state(), &cursor, PROFILE).is_err());
    cursor.filter_id = 0;
    cursor.md5 = "x".repeat(4097);
    assert!(timeline_request(&fixture_state(), &cursor, PROFILE).is_err());
}

#[test]
fn first_page_rejects_oversized_inputs_before_copying() {
    let mut input = TimelineCursor {
        session: vec![0; 65537],
        ..Default::default()
    };
    assert!(timeline_request(&fixture_state(), &input, PROFILE).is_err());
    std::mem::swap(&mut input.session, &mut input.secondary_session);
    assert!(timeline_request(&fixture_state(), &input, PROFILE).is_err());
    assert!(timeline_request(
        &fixture_state(),
        &TimelineCursor::default(),
        &"x".repeat(65537)
    )
    .is_err());
}

#[test]
fn first_page_requires_valid_feature_profile() {
    for invalid in ["", " ", "not-json", "{}", r#"{"snsAdRequestDataType":2}"#] {
        assert!(timeline_request(&fixture_state(), &TimelineCursor::default(), invalid).is_err());
    }
}

fn post(id: u64, xml: &str, extra: &[Vec<u8>]) -> Vec<u8> {
    let mut fields = vec![
        p::uint(1, id),
        p::bytes(2, b"fixture_self"),
        p::bytes(3, "测试昵称".as_bytes()),
        p::uint(4, 100),
        p::bytes(5, &p::buffer(xml.as_bytes())),
    ];
    fields.extend_from_slice(extra);
    p::message(&fields).unwrap()
}
fn xml() -> &'static str {
    "<TimeLineObject><username>fixture_self</username><contentDesc>测试 &amp; 文本</contentDesc><ContentObject><mediaList><media/><media/></mediaList></ContentObject></TimeLineObject>"
}
fn success(extra: &[Vec<u8>]) -> Vec<u8> {
    let mut fields = vec![p::bytes(1, &p::uint(1, 0))];
    fields.extend_from_slice(extra);
    p::message(&fields).unwrap()
}

#[test]
fn object_retains_full_ids_and_signed_own_comment_ids_without_raw_ui_data() {
    let comment = p::message(&[
        p::bytes(1, b"fixture_self"),
        p::bytes(2, "本人".as_bytes()),
        p::bytes(5, "普通评论".as_bytes()),
        p::uint(6, 101),
        p::int32(7, -7),
    ])
    .unwrap();
    let reply_comment = p::message(&[
        p::bytes(1, b"fixture_other"),
        p::bytes(2, "对方".as_bytes()),
        p::bytes(5, "回复评论".as_bytes()),
        p::uint(6, 1_700_000_002),
        p::int32(7, 12),
        p::int32(8, -7),
        p::bytes(9, b"fixture_self"),
    ])
    .unwrap();
    let deleted_comment = p::message(&[
        p::bytes(1, b"fixture_other"),
        p::bytes(2, "对方".as_bytes()),
        p::bytes(5, "已删除评论".as_bytes()),
        p::uint(6, 1_700_000_003),
        p::int32(7, 13),
        p::uint(13, 1),
    ])
    .unwrap();
    let raw = post(
        u64::MAX,
        xml(),
        &[
            p::uint(6, 2),
            p::uint(7, 0),
            p::uint(10, 1),
            p::bytes(12, &comment),
            p::bytes(12, &reply_comment),
            p::bytes(12, &deleted_comment),
        ],
    );
    let object = decode_post(&raw, "fixture_self").unwrap();
    assert_eq!(object.id, "18446744073709551615");
    assert_eq!(object.publisher, "fixture_self");
    assert_eq!(object.content, "测试 & 文本");
    assert_eq!(object.media_count, 2);
    assert_eq!(object.liked, Some(true));
    assert_eq!(object.comments.len(), 2);
    assert_eq!(object.comments[0].id, Some(-7));
    assert_eq!(object.comments[0].content, "普通评论");
    assert_eq!(object.comments[0].reply_comment_id, None);
    assert_eq!(object.comments[0].reply_username, None);
    assert_eq!(object.comments[1].id, Some(12));
    assert_eq!(object.comments[1].reply_comment_id, Some(-7));
    assert_eq!(
        object.comments[1].reply_username.as_deref(),
        Some("fixture_self")
    );
    assert_eq!(object.delete_flag, 0);
    // Field 16 is ExtFlag (non-zero on normal posts), not DeleteFlag (field 25).
    let ext_flag_raw = post(u64::MAX, xml(), &[p::uint(16, 3)]);
    assert_eq!(
        decode_post(&ext_flag_raw, "fixture_self")
            .unwrap()
            .delete_flag,
        0
    );
    let deleted_raw = post(u64::MAX, xml(), &[p::uint(25, 1)]);
    assert_eq!(
        decode_post(&deleted_raw, "fixture_self")
            .unwrap()
            .delete_flag,
        1
    );
    let view = serde_json::to_value(object).unwrap();
    assert_eq!(view["id"], "18446744073709551615");
    assert!(view.get("raw").is_none());
}

#[test]
fn reply_uses_fresh_wide_id_source_kind_and_timestamp() {
    let comment = p::message(&[
        p::bytes(1, b"fixture_other"),
        p::bytes(2, b"Other"),
        p::uint(3, 17),
        p::uint(4, 2),
        p::bytes(5, b"text"),
        p::uint(6, 101),
        p::uint(12, u64::MAX),
    ])
    .unwrap();
    let raw = post(42, xml(), &[p::bytes(12, &comment)]);
    let post = decode_post(&raw, "fixture_self").unwrap();
    let target = post.comments[0].reply_target().unwrap();
    assert_eq!(target.comment_id, 0);
    let body = action_request(
        &fixture_state(),
        &MomentAction {
            object_id: 42,
            publisher: "fixture_self",
            own_display_name: "Self",
            content: "reply",
            action_type: 2,
            created_at: 120,
            sequence: 1,
            reply_to: Some(target),
        },
    )
    .unwrap();
    let outer = p::decode(&body).unwrap();
    let group = p::decode(p::data(&outer, 2).unwrap()).unwrap();
    let action = p::decode(p::data(&group, 3).unwrap()).unwrap();
    let reference = p::decode(p::data(&group, 4).unwrap()).unwrap();
    for (fields, number, value) in [
        (&action, 7, 101),
        (&action, 12, u64::MAX),
        (&reference, 5, 2),
        (&reference, 6, 17),
    ] {
    assert!(
        matches!(p::optional(fields,number).unwrap(),Some(p::Value::Varint(v)) if *v == value)
    );
    }
}

#[test]
fn emoji_comment_encodes_sns_emoji_info_and_content_type() {
    let body = emoji_comment_request(
        &fixture_state(),
        &MomentAction {
            object_id: 99,
            publisher: "fixture_self",
            own_display_name: "Self",
            content: "",
            action_type: 2,
            created_at: 200,
            sequence: 2,
            reply_to: None,
        },
        &MomentCommentEmojiInput {
            md5: "0123456789abcdef0123456789abcdef",
            desc: "[大笑]",
            width: 120,
            height: 120,
            size: 1024,
        },
    )
    .unwrap();
    let outer = p::decode(&body).unwrap();
    let group = p::decode(p::data(&outer, 2).unwrap()).unwrap();
    let action = p::decode(p::data(&group, 3).unwrap()).unwrap();
    assert!(matches!(p::optional(&action, 18).unwrap(), Some(p::Value::Varint(1))));
    assert!(matches!(p::optional(&action, 23).unwrap(), Some(p::Value::Varint(2))));
    let emoji = p::decode(p::data(&action, 17).unwrap()).unwrap();
    assert_eq!(p::data(&emoji, 1).unwrap(), b"0123456789abcdef0123456789abcdef");
}

#[test]
fn object_rejects_publisher_mismatch_dtd_and_truncated_or_ambiguous_id() {
    for xml in [
        "<TimeLineObject><username>other_user</username></TimeLineObject>",
        "<!DOCTYPE x [<!ENTITY a SYSTEM 'file:///fixture'>]><x>&a;</x>",
        "<not-closed>",
    ] {
        assert!(decode_post(&post(1, xml, &[]), "fixture_self").is_err());
    }
    for id in [1u64 << 32, i32::MAX as u64 + 1] {
        let comment = p::message(&[p::bytes(1, b"fixture_self"), p::uint(7, id)]).unwrap();
        assert!(decode_post(&post(1, xml(), &[p::bytes(12, &comment)]), "fixture_self").is_err());
    }
    assert!(decode_post(&post(1, xml(), &[p::uint(1, 2)]), "fixture_self").is_err());
}

#[test]
fn like_state_distinguishes_unknown_false_and_own_list_membership() {
    assert_eq!(
        decode_post(&post(1, xml(), &[]), "fixture_self")
            .unwrap()
            .liked,
        None
    );
    assert_eq!(
        decode_post(&post(1, xml(), &[p::uint(6, 0)]), "fixture_self")
            .unwrap()
            .liked,
        Some(false)
    );
    let own = p::message(&[p::bytes(1, b"fixture_self"), p::bytes(2, b"self")]).unwrap();
    assert_eq!(
        decode_post(
            &post(1, xml(), &[p::bytes(9, &own), p::uint(6, 0)]),
            "fixture_self"
        )
        .unwrap()
        .liked,
        None
    );
    assert_eq!(
        decode_post(&post(1, xml(), &[p::bytes(9, &own)]), "fixture_self")
            .unwrap()
            .liked,
        Some(true)
    );
    assert!(decode_post(
        &post(1, xml(), &[p::bytes(9, &own), p::uint(6, u64::MAX)]),
        "fixture_self"
    )
    .is_err());
}

#[test]
fn timeline_preserves_first_hash_and_distinguishes_missing_and_empty_sessions() {
    let prior = TimelineCursor {
        max_id: 100,
        md5: "first-hash".into(),
        session: vec![1, 0xff],
        secondary_session: vec![2, 0x80],
        ..Default::default()
    };
    let body = success(&[
        p::uint(3, 1),
        p::bytes(4, &post(u64::MAX, xml(), &[])),
        p::bytes(11, &p::buffer(&[])),
    ]);
    let page = decode_timeline(&body, &prior, "fixture_self").unwrap();
    assert_eq!(page.cursor.max_id, u64::MAX);
    assert_eq!(page.cursor.md5, "first-hash");
    assert!(page.cursor.session.is_empty());
    assert_eq!(page.cursor.secondary_session, [2, 0x80]);
    assert!(!page.unchanged);
    let malformed = success(&[p::uint(3, 0), p::bytes(11, &[8, 2, 18, 1, 0xff])]);
    assert!(decode_timeline(&malformed, &prior, "fixture_self").is_err());
}

#[test]
fn detail_requires_explicit_zero_ret_and_exact_target() {
    let raw = post(u64::MAX, xml(), &[]);
    let reply = success(&[p::bytes(2, &raw)]);
    assert!(decode_detail(&reply, u64::MAX, "fixture_self").is_ok());
    assert!(decode_detail(&reply, u64::MAX - 1, "fixture_self").is_err());
    assert!(decode_detail(&p::bytes(2, &raw), u64::MAX, "fixture_self").is_err());
    let rejected = p::message(&[p::bytes(1, &p::int32(1, -9)), p::bytes(2, &raw)]).unwrap();
    let error = decode_detail(&rejected, u64::MAX, "fixture_self")
        .err()
        .unwrap();
    assert_eq!(
        wechat_protocol::ServiceRejected::find(&error),
        Some(&wechat_protocol::ServiceRejected::new(
            wechat_protocol::Service::Moments,
            -9
        ))
    );
}

#[test]
fn sparse_details_are_not_deletions_and_comment_ack_only_requires_readback() {
    for received in [42, 43] {
        let raw = success(&[p::bytes(2, &p::uint(1, received))]);
        assert!(decode_detail_or_deleted(&raw, 43, "fixture_self").is_err());
        assert!(decode_comment_reply(&raw, 43, "fixture_self")
            .unwrap()
            .is_none());
    }
    assert!(decode_comment_reply(&success(&[]), 43, "fixture_self")
        .unwrap()
        .is_none());
    assert!(decode_comment_reply(&p::bytes(1, &p::int32(1, -9)), 43, "fixture_self").is_err());
    let raw = success(&[p::bytes(2, &post(43, xml(), &[]))]);
    assert_eq!(
        decode_comment_reply(&raw, 43, "fixture_self")
            .unwrap()
            .unwrap()
            .id,
        "43"
    );
}

#[test]
fn operation_ack_checks_packed_unpacked_counts_and_signed_errors() {
    for response in [
        success(&[p::uint(2, 0)]),
        success(&[p::uint(2, 1), p::uint(3, 0)]),
        success(&[p::uint(2, 1), p::bytes(3, &[0])]),
    ] {
        decode_operation(&response).unwrap();
    }
    let rejected = success(&[p::uint(2, 1), p::int32(3, -1)]);
    let err = decode_operation(&rejected).unwrap_err();
    assert_eq!(
        wechat_protocol::ServiceRejected::find(&err),
        Some(&wechat_protocol::ServiceRejected::new(
            wechat_protocol::Service::Moments,
            -1
        ))
    );
    for response in [
        success(&[]),
        success(&[p::uint(2, 1)]),
        success(&[p::uint(2, 0), p::uint(3, 0)]),
        success(&[p::uint(2, 1), p::bytes(3, &[0x80])]),
        success(&[p::uint(2, 2), p::bytes(3, &[0, 0])]),
    ] {
        assert!(decode_operation(&response).is_err());
    }
}

#[test]
fn media_fingerprint_ignores_reactions_but_changes_with_source_material() {
    let post = |url: &str, count: u64| {
        let xml = format!("<TimeLineObject><ContentObject><mediaList><media><type>2</type><url>{url}</url></media></mediaList></ContentObject></TimeLineObject>");
        decode_post(
            &p::message(&[
                p::uint(1, 100),
                p::bytes(2, b"fixture_publisher"),
                p::bytes(5, &p::buffer(xml.as_bytes())),
                p::uint(7, count),
            ])
            .unwrap(),
            "fixture_self",
        )
        .unwrap()
    };
    let first = post("https://mmsns.qpic.cn/fixture-one", 0);
    let reacted = post("https://mmsns.qpic.cn/fixture-one", 2);
    let changed = post("https://mmsns.qpic.cn/fixture-two", 2);
    assert_eq!(first.media[0].cache_key, reacted.media[0].cache_key);
    assert_ne!(first.media[0].cache_key, changed.media[0].cache_key);
    assert_eq!(
        first.media[0].cache_key,
        "a26d3a39d10daf10952c04183d763f1e9577c64241d62563b27650ffa544e997"
    );
    assert_ne!(first.raw, reacted.raw);
}

#[test]
fn object_decodes_location_element_when_city_or_poi_present() {
    let xml_with_loc = r#"<TimelineObject><username>fixture_self</username><contentDesc>打卡</contentDesc><location city="上海市" latitude="31.230400" longitude="121.473700" poiName="外滩" poiAddress="中山东一路" poiScale="0"/><ContentObject><mediaList/></ContentObject></TimelineObject>"#;
    let decoded = decode_post(&post(888, xml_with_loc, &[]), "fixture_self").unwrap();
    let loc = decoded.location.as_ref().expect("location parsed");
    assert_eq!(loc.city, "上海市");
    assert_eq!(loc.poi_name, "外滩");
    assert_eq!(loc.poi_address, "中山东一路");
    assert_eq!(loc.latitude, Some(31.2304));
    assert_eq!(loc.longitude, Some(121.4737));

    let empty_loc = r#"<TimelineObject><username>fixture_self</username><location latitude="0" longitude="0"/><ContentObject><mediaList/></ContentObject></TimelineObject>"#;
    assert!(decode_post(&post(889, empty_loc, &[]), "fixture_self")
        .unwrap()
        .location
        .is_none());
}

#[test]
fn user_page_response_decodes_ret_tips_and_cursor() {
    let obj = post(555, xml(), &[]);
    let sns_user_info = p::message(&[
        p::uint(1, 1),
        p::bytes(2, b"http://mmsns.qpic.cn/mmsns/bg_test_1/0"),
        p::uint(3, 987654321),
    ])
    .unwrap();
    let reply = p::message(&[
        p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
        p::bytes(2, b"md5_first"),
        p::uint(3, 1),
        p::bytes(4, &obj),
        p::uint(5, 12),
        p::bytes(6, &sns_user_info),
        p::bytes(12, "朋友仅展示最近三天的朋友圈".as_bytes()),
    ])
    .unwrap();
    let page = decode_user_page(&reply, &UserPageCursor::default(), "fixture_self").unwrap();
    assert_eq!(page.posts.len(), 1);
    assert_eq!(page.posts[0].id, "555");
    assert_eq!(page.cursor.md5, "md5_first");
    assert_eq!(page.cursor.max_id, 555);
    assert_eq!(page.total_count, Some(12));
    assert_eq!(page.ret_tips.as_deref(), Some("朋友仅展示最近三天的朋友圈"));
    assert_eq!(
        page.cover_url.as_deref(),
        Some("https://mmsns.qpic.cn/mmsns/bg_test_1/0")
    );
    assert_eq!(page.cover_object_id.as_deref(), Some("987654321"));
    assert!(!page.unchanged);
    assert!(!page.reached_end);

    for code in [202u64, 207u64, 203u64] {
        let terminal = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, code)]).unwrap()),
            p::bytes(2, b"md5_end"),
            p::uint(3, 0),
        ])
        .unwrap();
        let page = decode_user_page(&terminal, &UserPageCursor::default(), "fixture_self").unwrap();
        assert!(page.posts.is_empty());
        assert!(page.reached_end);
        assert_eq!(page.prunes_older, matches!(code, 202 | 207));
        assert_eq!(page.oldest_regular, None);
    }

    let top_obj = post(100, xml(), &[]);
    let regular_obj = post(555, xml(), &[]);
    let with_top = p::message(&[
        p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
        p::bytes(2, b"md5_top"),
        p::uint(3, 1),
        p::bytes(4, &regular_obj),
        p::bytes(19, &top_obj),
        p::uint(20, 444),
    ])
    .unwrap();
    let page = decode_user_page(&with_top, &UserPageCursor::default(), "fixture_self").unwrap();
    assert_eq!(page.posts.len(), 2);
    assert_eq!(page.posts[0].id, "100");
    assert_eq!(page.posts[1].id, "555");
    assert_eq!(page.oldest_regular, Some(555));
    assert_eq!(page.cursor.max_id, 555);
    assert_eq!(page.continue_id, Some(444));

    let gap_page = p::message(&[
        p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
        p::bytes(2, b""),
        p::uint(3, 0),
        p::uint(20, 321),
    ])
    .unwrap();
    let page = decode_user_page(
        &gap_page,
        &UserPageCursor {
            md5: String::new(),
            max_id: 555,
        },
        "fixture_self",
    )
    .unwrap();
    assert!(page.posts.is_empty());
    assert!(!page.reached_end);
    assert_eq!(page.cursor.max_id, 321);

    let rejected = p::message(&[
        p::bytes(1, &p::message(&[p::uint(1, (-1i64) as u64)]).unwrap()),
        p::bytes(2, b"md5_err"),
        p::uint(3, 0),
    ])
    .unwrap();
    assert!(decode_user_page(&rejected, &UserPageCursor::default(), "fixture_self").is_err());

    for code in [2001u64, 2003u64, 2004u64, 2005u64] {
        let restricted = p::message(&[
            p::bytes(1, &p::message(&[p::uint(1, code)]).unwrap()),
            p::bytes(2, b"md5_priv"),
            p::uint(3, 0),
        ])
        .unwrap();
        let page =
            decode_user_page(&restricted, &UserPageCursor::default(), "fixture_self").unwrap();
        assert!(page.reached_end);
        assert!(page.visibility_restricted);
    }
}

#[test]
fn decode_detail_or_deleted_treats_absent_empty_or_zero_id_object_as_none() {
    let base_ok = p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap());
    let absent = p::message(std::slice::from_ref(&base_ok)).unwrap();
    assert!(decode_detail_or_deleted(&absent, 100, "fixture_self")
        .unwrap()
        .is_none());

    let empty_obj = p::message(&[base_ok.clone(), p::bytes(2, &[])]).unwrap();
    assert!(decode_detail_or_deleted(&empty_obj, 100, "fixture_self")
        .unwrap()
        .is_none());

    let zero_id_obj = p::message(&[
        base_ok.clone(),
        p::bytes(2, &p::message(&[p::uint(1, 0)]).unwrap()),
    ])
    .unwrap();
    assert!(decode_detail_or_deleted(&zero_id_obj, 100, "fixture_self")
        .unwrap()
        .is_none());

    let valid_obj = post(100, xml(), &[]);
    let present = p::message(&[base_ok, p::bytes(2, &valid_obj)]).unwrap();
    assert_eq!(
        decode_detail_or_deleted(&present, 100, "fixture_self")
            .unwrap()
            .unwrap()
            .id,
        "100"
    );

    let rejected = p::message(&[p::bytes(
        1,
        &p::message(&[p::uint(1, (-200i64) as u64)]).unwrap(),
    )])
    .unwrap();
    assert!(decode_detail_or_deleted(&rejected, 100, "fixture_self").is_err());
}

#[test]
fn comment_images_use_standard_sns_fields_without_mixing_mobile_aliases() {
    let image = [
        p::bytes(1, b"https://mmsns.qpic.cn/standard/orig"),
        p::bytes(2, b"orig_token"),
        p::bytes(3, b"12345"),
        p::bytes(4, b"1"),
        p::bytes(5, b"https://mmsns.qpic.cn/standard/thumb"),
        p::bytes(6, b"thumb_token"),
        p::bytes(7, b"67890"),
        p::bytes(8, b"2"),
        p::uint(9, 640),
        p::uint(10, 480),
    ]
    .concat();
    let conflict = [image.clone(), p::uint(3, 320)].concat();
    let bad_token = [image.clone(), p::bytes(6, b"other")].concat();
    let comment = [
        p::bytes(1, b"friend_a"),
        p::bytes(5, b"text"),
        p::uint(6, 1700000000),
        p::uint(7, 4),
        p::bytes(21, &conflict),
        p::bytes(21, &image),
        p::bytes(21, &bad_token),
    ]
    .concat();
    let post = decode_post(&post(123, xml(), &[p::bytes(12, &comment)]), "fixture_self").unwrap();
    let images = &post.comments[0].images;
    assert_eq!(images.len(), 1);
    let projected = &images[0];
    assert_eq!(
        (projected.index, projected.width, projected.height),
        (1, Some(640), Some(480))
    );
    assert_eq!(
        projected.cache_key,
        hex::encode(wechat_protocol::crypto::sha256(&image))
    );
    assert!(projected
        .material(false)
        .unwrap()
        .url()
        .contains("token=orig_token"));
    assert!(projected
        .material(true)
        .unwrap()
        .url()
        .contains("token=thumb_token"));
    let json = serde_json::to_string(projected).unwrap();
    assert!(!json.contains("_token") && !json.contains("/standard/"));
}

#[test]
fn comment_decodes_images_and_emojis_without_exposing_secrets() {
    let inner_emoji = p::message(&[
        p::bytes(1, b"0123456789abcdef0123456789abcdef"),
        p::bytes(2, b"https://wxapp.tc.qq.com/emoji.gif"),
        p::bytes(5, b"https://wxapp.tc.qq.com/emoji.enc"),
        p::bytes(6, b"00112233445566778899aabbccddeeff"),
    ])
    .unwrap();
    let sns_emoji = p::message(&[
        p::bytes(1, b"0123456789abcdef0123456789abcdef"),
        p::bytes(2, &p::buffer(&inner_emoji)),
        p::uint(3, 120),
        p::uint(4, 120),
        p::uint(5, 4096),
        p::bytes(6, "哈哈".as_bytes()),
    ])
    .unwrap();
    let sns_image = p::message(&[
        p::bytes(1, b"https://mmsns.qpic.cn/comment/orig.jpg"),
        p::bytes(2, b"orig_tok"),
        p::uint(3, 800),
        p::uint(4, 600),
        p::bytes(8, b"https://mmsns.qpic.cn/comment/thumb.jpg"),
        p::bytes(9, b"thumb_tok"),
        p::bytes(10, b"12345"),
        p::bytes(11, b"1"),
        p::bytes(12, b"67890"),
        p::bytes(13, b"1"),
    ])
    .unwrap();
    let comment_item = p::message(&[
        p::bytes(1, b"friend_a"),
        p::bytes(2, b"Friend A"),
        p::bytes(5, b"nice"),
        p::uint(6, 1700000000),
        p::uint(7, 42),
        p::bytes(15, &sns_emoji),
        p::bytes(21, &sns_image),
    ])
    .unwrap();
    let obj = post(777, xml(), &[p::bytes(12, &comment_item)]);
    let decoded = decode_post(&obj, "fixture_self").unwrap();
    assert_eq!(decoded.comments.len(), 1);
    let comment = &decoded.comments[0];
    assert_eq!(comment.emojis.len(), 1);
    assert_eq!(comment.emojis[0].desc, "哈哈");
    assert!(comment.emojis[0].available);
    assert_eq!(
        comment.emojis[0].url(),
        Some("https://wxapp.tc.qq.com/emoji.gif")
    );
    assert_eq!(comment.images.len(), 1);
    assert!(comment.images[0].preview_available);
    assert!(comment.images[0].original_available);
    assert!(comment.images[0]
        .material(true)
        .unwrap()
        .url()
        .contains("token=thumb_tok"));

    let serialized = serde_json::to_string(comment).unwrap();
    assert!(!serialized.contains("orig_tok"));
    assert!(!serialized.contains("thumb_tok"));
    assert!(!serialized.contains("00112233445566778899aabbccddeeff"));
}

#[test]
fn plain_post_extends_only_the_upstream_platform_report() {
    use super::post::*;
    use wechat_protocol::moments as up;
    let state = fixture_state();
    let mut intent = MomentPostIntent {
        created_at: 1_790_000_000,
        visibility: MomentPostVisibility::OnlyMe,
        with_users: vec![],
        location: None,
        wc_report: vec![1, 2, 3],
        payload: MomentPostPayload::PlainText {
            content: "Hello & 世界".into(),
        },
    };
    let object = up::PostObject::new(
        state.own_username.clone(),
        intent.created_at,
        "Hello & 世界".into(),
        up::PostContent::Text,
    );
    let mut expected = up::post_request(
        &state,
        &up::PostRequest::new(
            object,
            up::post_client_id(intent.created_at, &up::PostContent::Text),
            up::PostVisibility::OnlyMe,
            vec![],
        ),
    )
    .unwrap();
    expected.extend(p::bytes(
        28,
        &p::buffer(&p::bytes(3, &p::buffer(&intent.wc_report))),
    ));
    assert_eq!(post_request(&state, &intent).unwrap(), expected);
    intent.with_users.push("wxid_peer".into());
    assert!(post_request(&state, &intent).is_err());
    intent.with_users.clear();
    for peer in ["room@qy_g", "broken@chatroom.extra", "bad user"] {
        intent.visibility = MomentPostVisibility::VisibleTo {
            users: vec![peer.into()],
            tag_ids: vec![],
        };
        assert!(post_request(&state, &intent).is_err());
    }
    intent.visibility = MomentPostVisibility::VisibleTo {
        users: vec!["wxid_peer".into()],
        tag_ids: vec![17],
    };
    intent.payload = MomentPostPayload::Images {
        images: vec![MomentUploadedImage {
            url: "https://mmsns.qpic.cn/photo".into(),
            thumb_url: "https://mmsns.qpic.cn/thumb".into(),
            width: 320,
            height: 240,
            total_size: 4096,
        }],
    };
    let fields = p::decode(&post_request(&state, &intent).unwrap()).unwrap();
    assert_eq!(p::scalar(&fields, 16).unwrap(), 1);
    assert_eq!(p::scalar(&fields, 38).unwrap(), 1);
    assert!(p::optional(&fields, 14).unwrap().is_none());
    assert!(p::optional(&fields, 28).unwrap().is_some());
    intent.location = Some(MomentPostLocation {
        city: "City".into(),
        latitude: 1.0,
        longitude: 2.0,
        poi_name: "A & B".into(),
        poi_address: String::new(),
        poi_scale: 0.0,
        poi_info_url: String::new(),
        poi_classify_id: String::new(),
        poi_classify_type: 0,
        poi_clickable_status: 0,
        country: String::new(),
        poi_address_name: String::new(),
    });
    let located = p::decode(&post_request(&state, &intent).unwrap()).unwrap();
    assert!(fields
        .iter()
        .filter(|f| f.number != 2)
        .eq(located.iter().filter(|f| f.number != 2)));
    let xml = String::from_utf8(p::unbuffer(p::data(&located, 2).unwrap()).unwrap()).unwrap();
    assert!(xml.contains("<location ") && xml.contains("A &amp; B"));
    intent.payload = MomentPostPayload::Images { images: vec![] };
    assert!(post_request(&state, &intent).is_err());
}

#[test]
fn mobile_post_keeps_upstream_card_shape_and_video_extensions() {
    use wechat_protocol::moments as up;
    let state = fixture_state();
    let mut intent = MomentPostIntent {
        created_at: 1700000000,
        visibility: MomentPostVisibility::Friends,
        with_users: vec![],
        location: None,
        wc_report: vec![1, 2, 3],
        payload: MomentPostPayload::ShareCard {
            content: "hello".into(),
            card: MomentPostShareCard::Link {
                title: "T".into(),
                url: "https://example.com/a".into(),
                description: String::new(),
                source_name: String::new(),
                thumb_url: String::new(),
            },
        },
    };
    let xml = |post: &MomentPostIntent| {
        let fields = p::decode(&post_request(&state, post).unwrap()).unwrap();
        assert!(p::optional(&fields, 28).unwrap().is_some());
        String::from_utf8(p::unbuffer(p::data(&fields, 2).unwrap()).unwrap()).unwrap()
    };
    let envelope = |post: &MomentPostIntent| {
        let mut fields = p::decode(&post_request(&state, post).unwrap()).unwrap();
        fields.retain(|field| field.number != 2);
        fields
    };
    let plain = envelope(&intent);
    let object = up::PostObject::new(
        state.own_username.clone(),
        intent.created_at,
        "hello".into(),
        up::PostContent::Link(up::PostLink::new(
            "T".into(),
            "https://example.com/a".into(),
        )),
    );
    assert_eq!(
        p::data(&plain, 7).unwrap(),
        up::post_client_id(intent.created_at, &object.content).as_bytes()
    );
    assert_ne!(
        p::data(&plain, 7).unwrap(),
        up::post_client_id(intent.created_at, &up::PostContent::Text).as_bytes()
    );
    assert_eq!(
        xml(&intent),
        up::post_timeline_object(&object, &up::PostVisibility::Everyone).unwrap()
    );
    if let MomentPostPayload::ShareCard {
        card:
            MomentPostShareCard::Link {
                description,
                thumb_url,
                ..
            },
        ..
    } = &mut intent.payload
    {
        *description = "a & <tag>".into();
        *thumb_url = "https://example.com/thumbnail".into();
    }
    let link = xml(&intent);
    assert!(plain == envelope(&intent));
    assert!(link.contains("<description>a &amp; &lt;tag&gt;</description>"));
    assert!(link.contains("<contentDescScene>3</contentDescScene>"));
    intent.payload = MomentPostPayload::SingleVideoText {
        content: "<videoDuration>0</videoDuration>".into(),
        video: MomentUploadedVideo {
            url: "https://mmsns.qpic.cn/v".into(),
            thumb_url: "https://mmsns.qpic.cn/t".into(),
            md5: "a".repeat(32),
            width: 320,
            height: 240,
            total_size: 4096,
            duration_seconds: 7,
        },
        multi_spec: Some(MomentVideoMultiSpec {
            quality_level: 2,
            raw_multi_spec: "abc".into(),
        }),
    };
    let movie = xml(&intent);
    assert!(movie.contains("<videoDuration>7</videoDuration>"));
    assert!(movie.contains("<value>YWJj</value>"));
    assert!(movie.contains("&lt;videoDuration&gt;0&lt;/videoDuration&gt;"));
    assert!(movie.contains("<contentStyle>15</contentStyle>"));
    assert!(movie.contains("<size width=\"320\" height=\"240\" totalSize=\"4096\"/>"));
}

#[test]
fn post_request_builds_rich_share_cards_and_validates_urls() {
    use super::post::{
        post_request, MomentPostIntent, MomentPostPayload, MomentPostShareCard,
        MomentPostVisibility,
    };

    let state = wechat_protocol::AccountState {
        schema: 1,
        device: wechat_protocol::DeviceProfile {
            device_id: vec![b'A'; 16],
            device_type: "iOS".into(),
            client_version: -227271398,
        },
        uin: 42,
        own_username: "wxid_self".into(),
        cookie: vec![1, 2],
        session_key: vec![1; 16],
        request_key: vec![2; 24],
        response_key: vec![3; 24],
        auto_auth_key: vec![],
        key_info: vec![],
        database_password: vec![],
        auth_snapshot: wechat_protocol::AuthSnapshot::default(),
        long_host: "long.weixin.qq.com".into(),
        short_host: "szshort.weixin.qq.com".into(),
    };
    let base_intent = |card| MomentPostIntent {
        created_at: 1_790_000_000,
        visibility: MomentPostVisibility::OnlyMe,
        with_users: vec![],
        location: None,
        wc_report: vec![1, 2, 3],
        payload: MomentPostPayload::ShareCard {
            content: "Look & share".into(),
            card,
        },
    };

    let photo = |cover| MomentPostShareCard::PhotoArticle {
        title: "photo set".into(),
        url: "https://mp.weixin.qq.com/s/example".into(),
        source_username: "gh_fixture".into(),
        source_name: "Test".into(),
        photo_count: 5,
        uploaded: cover,
    };
    assert!(post_request(&state, &base_intent(photo(None))).is_err());
    let cover = wechat_protocol::moments::PostMedia::new(
        "https://example.com/1".into(),
        "https://example.com/t".into(),
        String::new(),
        (400, 600),
        123,
    );
    for card in [
        photo(Some(Box::new(cover))),
        MomentPostShareCard::Link {
            title: "Example <1>".into(),
            description: "Desc".into(),
            url: "https://example.com/a".into(),
            thumb_url: "https://example.com/t.jpg".into(),
            source_name: "Example".into(),
        },
        MomentPostShareCard::Article {
            title: "Article".into(),
            digest: "Digest".into(),
            url: "https://mp.weixin.qq.com/s?__biz=MzA=&mid=1&idx=1&sn=abc".into(),
            cover_url: String::new(),
            source_username: "gh_example".into(),
            source_name: "Pub".into(),
        },
        MomentPostShareCard::ChannelsVideo {
            object_id: "obj_1".into(),
            object_nonce_id: "nonce_1".into(),
            nickname: "Creator".into(),
            username: "finder_1".into(),
            avatar: String::new(),
            desc: "Clip".into(),
            cover_url: String::new(),
            media_url: String::new(),
        },
        MomentPostShareCard::ChannelsLive {
            live_id: "live_1".into(),
            object_id: "obj_2".into(),
            nonce_id: "nonce_2".into(),
            finder_username: "finder_2".into(),
            nickname: "Host".into(),
            head_url: String::new(),
            desc: "Live".into(),
            cover_url: String::new(),
            as_invite: true,
        },
        MomentPostShareCard::Music {
            title: "Song".into(),
            singer: "Singer".into(),
            web_url: "https://example.com/song".into(),
            data_url: "https://example.com/song.mp3".into(),
            low_band_url: String::new(),
            cover_url: String::new(),
            app_id: String::new(),
        },
        MomentPostShareCard::MusicShare {
            title: "Song 2".into(),
            singer: "Artist".into(),
            album: "Album".into(),
            web_url: "https://example.com/song2".into(),
            data_url: String::new(),
            cover_url: String::new(),
            mid: "mid_1".into(),
            mv_object_id: String::new(),
            mv_nonce_id: String::new(),
            duration: 180,
            app_id: String::new(),
        },
        MomentPostShareCard::TingListen {
            listen_id: "listen_1".into(),
            listen_item: "b64".into(),
            item_type: 1,
            title: "Podcast".into(),
            url: String::new(),
        },
        MomentPostShareCard::TingCategory {
            category_id: "cat_1".into(),
            category_item: "b64".into(),
            item_type: 2,
            title: "Playlist".into(),
            url: String::new(),
        },
        MomentPostShareCard::MiniProgram {
            title: "Mini".into(),
            description: String::new(),
            url: String::new(),
            app_username: "gh_app@app".into(),
            page_path: "pages/index".into(),
            version: 1,
            thumb_url: String::new(),
        },
        MomentPostShareCard::LiteApp {
            title: "Lite".into(),
            description: String::new(),
            url: String::new(),
            app_id: "wx_lite".into(),
            path: "index".into(),
            query: String::new(),
            thumb_url: String::new(),
        },
    ] {
        let req = post_request(&state, &base_intent(card.clone())).unwrap();
        let fields = p::decode(&req).unwrap();
        let xml = String::from_utf8(p::unbuffer(p::data(&fields, 2).unwrap()).unwrap()).unwrap();
        roxmltree::Document::parse(&xml).unwrap();
        match card {
            MomentPostShareCard::ChannelsVideo { .. } => {
                assert!(xml.contains("<finderFeed>"));
                assert!(xml.contains("<contentDescScene>3</contentDescScene>"));
            }
            MomentPostShareCard::ChannelsLive {
                as_invite: true, ..
            } => {
                assert!(xml.contains("<finderLiveInvite>"));
                let mut ordinary = card;
                if let MomentPostShareCard::ChannelsLive { as_invite, .. } = &mut ordinary {
                    *as_invite = false;
                }
                let body = post_request(&state, &base_intent(ordinary)).unwrap();
                let decoded = p::decode(&body).unwrap();
                let xml =
                    String::from_utf8(p::unbuffer(p::data(&decoded, 2).unwrap()).unwrap()).unwrap();
                assert!(
                    xml.contains("<finderLive>")
                        && xml.contains("<contentDescScene>3</contentDescScene>")
                );
            }
            MomentPostShareCard::PhotoArticle { .. } => {
                assert!(
                    xml.contains("<piccount>5</piccount>") && xml.contains("https://example.com/1")
                );
            }
            MomentPostShareCard::LiteApp { .. } => assert!(xml.contains("<liteApp>")),
            _ => {}
        }
    }

    let extract_xml = |req: &[u8]| -> String {
        let fields = wechat_protocol::protobuf::decode(req).unwrap();
        let obj_desc = wechat_protocol::protobuf::data(&fields, 2).unwrap();
        let xml_bytes = wechat_protocol::protobuf::unbuffer(obj_desc).unwrap();
        String::from_utf8(xml_bytes).unwrap()
    };

    let mp_article_req = post_request(
        &state,
        &MomentPostIntent {
            payload: MomentPostPayload::ShareCard {
                content: String::new(),
                card: MomentPostShareCard::Article {
                    title: "Fixture Article".into(),
                    digest: String::new(),
                    url: "https://mp.weixin.qq.com/s?__biz=MzA=&mid=1&idx=1&sn=abc".into(),
                    cover_url: String::new(),
                    source_username: String::new(),
                    source_name: String::new(),
                },
            },
            ..base_intent(MomentPostShareCard::Link {
                title: "unused".into(),
                description: String::new(),
                url: "https://example.com".into(),
                thumb_url: String::new(),
                source_name: String::new(),
            })
        },
    )
    .unwrap();
    let mp_xml = extract_xml(&mp_article_req);
    assert!(mp_xml.contains("<ispaysubscribe>0</ispaysubscribe>"));
    let mp_doc = roxmltree::Document::parse(&mp_xml).unwrap();
    let root = mp_doc.root_element();
    for name in [
        "sourceUserName",
        "sourceNickName",
        "publicPhotoAccountUserName",
        "publicPhotoAccountNickName",
    ] {
        assert!(!root
            .children()
            .find(|n| n.has_tag_name(name))
            .unwrap()
            .has_children());
    }
    let object = root
        .children()
        .find(|n| n.has_tag_name("ContentObject"))
        .unwrap();
    assert_eq!(
        object
            .children()
            .find(|n| n.has_tag_name("title"))
            .unwrap()
            .text(),
        Some("Fixture Article")
    );
    assert!(!object
        .children()
        .find(|n| n.has_tag_name("description"))
        .unwrap()
        .has_children());
    assert!(!mp_xml.contains("<ispaysubscribe>false</ispaysubscribe>"));
    assert!(!mp_xml.contains("<contentSubStyle>"));

    let non_mp_article_req = post_request(
        &state,
        &base_intent(MomentPostShareCard::Article {
            title: "External Article".into(),
            digest: String::new(),
            url: "https://example.com/article".into(),
            cover_url: String::new(),
            source_username: String::new(),
            source_name: String::new(),
        }),
    )
    .unwrap();
    let non_mp_xml = extract_xml(&non_mp_article_req);
    assert!(non_mp_xml.contains("<contentStyle>3</contentStyle>"));
    assert!(!non_mp_xml.contains("<mmreadershare>"));

    let link_thumb_req = post_request(
        &state,
        &base_intent(MomentPostShareCard::Link {
            title: "Link With Thumb".into(),
            description: String::new(),
            url: "https://example.com/post".into(),
            thumb_url: "https://example.com/thumb.jpg".into(),
            source_name: String::new(),
        }),
    )
    .unwrap();
    let link_xml = extract_xml(&link_thumb_req);
    assert!(link_xml.contains("<media><id>0</id><type>2</type>"));
    assert!(link_xml.contains("<url type=\"1\">https://example.com/thumb.jpg</url>"));
    assert!(link_xml.contains("<thumb type=\"1\">https://example.com/thumb.jpg</thumb>"));

    // Invalid scheme rejected
    let bad = base_intent(MomentPostShareCard::Link {
        title: "Bad".into(),
        description: String::new(),
        url: "javascript:alert(1)".into(),
        thumb_url: String::new(),
        source_name: String::new(),
    });
    assert!(post_request(&state, &bad).is_err());
}

#[test]
fn share_card_reader_recognizes_live_music_and_mini_program() {
    for (xml, expected_kind, expected_source) in [
        (
            "<TimelineObject><ContentObject><contentStyle>34</contentStyle><finderLive><desc>Live</desc><nickname>Host</nickname></finderLive></ContentObject></TimelineObject>",
            "channels_live",
            "Host",
        ),
        (
            "<TimelineObject><ContentObject><contentStyle>4</contentStyle><title>Song</title></ContentObject><musicInfo><title>Song</title><singer>Singer</singer></musicInfo></TimelineObject>",
            "music",
            "Singer",
        ),
        (
            "<TimelineObject><sourceNickName>Shop</sourceNickName><ContentObject><contentStyle>30</contentStyle><title>Item</title></ContentObject><weappInfo><appUserName>gh_shop@app</appUserName></weappInfo></TimelineObject>",
            "mini_program",
            "Shop",
        ),
        (
            "<TimelineObject><sourceNickName>Lite</sourceNickName><ContentObject><contentStyle>41</contentStyle><title>Page</title></ContentObject><liteApp><appId>wx_1</appId></liteApp></TimelineObject>",
            "lite_app",
            "Lite",
        ),
    ] {
        let doc = roxmltree::Document::parse(xml).unwrap();
        let share = super::media::share(&doc).unwrap();
        assert_eq!(share.kind, expected_kind);
        assert_eq!(share.source, expected_source);
    }
}

#[test]
fn share_card_reader_extracts_music_audio_cover_and_all_rea_dynamic_types() {
    let classic_music = "<TimelineObject><appInfo><id>wx5aa333606550dfd5</id><appName>QQ音乐</appName></appInfo><ContentObject><contentStyle>4</contentStyle><title>Fixture Song</title><description>Fixture Singer</description><contentUrl>https://example.invalid/song</contentUrl><mediaList><media><url>http://example.invalid/audio.mp3</url><lowBandUrl>http://example.invalid/audio_low.mp3</lowBandUrl><thumb>https://example.invalid/cover.jpg</thumb></media></mediaList></ContentObject></TimelineObject>";
    let doc = roxmltree::Document::parse(classic_music).unwrap();
    let share = super::media::share(&doc).unwrap();
    assert_eq!(share.kind, "music");
    assert_eq!(share.title, "Fixture Song");
    assert_eq!(share.subtitle.as_deref(), Some("Fixture Singer"));
    assert_eq!(share.app_name.as_deref(), Some("QQ音乐"));
    assert_eq!(share.app_id.as_deref(), Some("wx5aa333606550dfd5"));
    assert_eq!(
        share.web_url.as_deref(),
        Some("https://example.invalid/song")
    );
    assert_eq!(
        share.audio_url.as_deref(),
        Some("http://example.invalid/audio.mp3")
    );
    assert_eq!(
        share.low_audio_url.as_deref(),
        Some("http://example.invalid/audio_low.mp3")
    );
    assert_eq!(
        share.cover_url.as_deref(),
        Some("https://example.invalid/cover.jpg")
    );

    let mv_music = "<TimelineObject><appInfo><appName>网易云音乐</appName></appInfo><ContentObject><contentStyle>42</contentStyle><title>MV Song</title><contentUrl>https://example.invalid/mv</contentUrl><musicShareItem><mid>m1</mid><mvSingerName>MV Artist</mvSingerName><mvAlbumName>MV Album</mvAlbumName><musicDuration>195000</musicDuration><mvCoverUrl>https://example.invalid/mv.jpg</mvCoverUrl></musicShareItem></ContentObject></TimelineObject>";
    let doc = roxmltree::Document::parse(mv_music).unwrap();
    let share = super::media::share(&doc).unwrap();
    assert_eq!(share.kind, "music");
    assert_eq!(share.album.as_deref(), Some("MV Album"));
    assert_eq!(share.duration_ms, Some(195_000));
    assert_eq!(share.item_id.as_deref(), Some("m1"));

    for (xml, expected_kind) in [
        ("<TimelineObject><ContentObject><contentStyle>47</contentStyle><title>Podcast</title><tingListenItem><listenId>l1</listenId></tingListenItem></ContentObject></TimelineObject>", "ting_listen"),
        ("<TimelineObject><ContentObject><contentStyle>48</contentStyle><title>Playlist</title><tingCategoryItem><categoryId>c1</categoryId></tingCategoryItem></ContentObject></TimelineObject>", "ting_category"),
        ("<TimelineObject><ContentObject><contentStyle>36</contentStyle><finderMegaVideo><objectId>o1</objectId><desc>Long Video</desc><nickname>Author</nickname></finderMegaVideo></ContentObject></TimelineObject>", "channels_mega_video"),
        ("<TimelineObject><ContentObject><contentStyle>26</contentStyle><title>My Note</title><noteinfo><noteauthor>Author</noteauthor></noteinfo></ContentObject></TimelineObject>", "note"),
        ("<TimelineObject><ContentObject><contentStyle>50</contentStyle><title>AI Q&amp;A</title><chatbothistory><summary>Summary</summary></chatbothistory></ContentObject></TimelineObject>", "chat_history"),
        ("<TimelineObject><ContentObject><contentStyle>32</contentStyle><finderNameCard><nickname>Finder User</nickname><authJob>Creator</authJob></finderNameCard></ContentObject></TimelineObject>", "finder_card"),
        ("<TimelineObject><ContentObject><contentStyle>33</contentStyle><finderTopic><topic>Topic Name</topic></finderTopic></ContentObject></TimelineObject>", "finder_topic"),
        ("<TimelineObject><ContentObject><contentStyle>35</contentStyle><finderShopWindowShare><productTitle>Item</productTitle><sellingPriceWording>¥99</sellingPriceWording></finderShopWindowShare></ContentObject></TimelineObject>", "finder_shop"),
        ("<TimelineObject><ContentObject><contentStyle>5</contentStyle><streamvideo><streamvideotitle>Stream</streamvideotitle><streamvideourl>https://example.invalid/v.mp4</streamvideourl></streamvideo></ContentObject></TimelineObject>", "stream_video"),
        ("<TimelineObject><ContentObject><contentStyle>10</contentStyle><title>Sticker Pack</title></ContentObject></TimelineObject>", "sticker_pack"),
        ("<TimelineObject><ContentObject><contentStyle>99</contentStyle><title>Custom App Share</title></ContentObject></TimelineObject>", "app_share"),
    ] {
        let doc = roxmltree::Document::parse(xml).unwrap();
        let share = super::media::share(&doc).unwrap();
        assert_eq!(share.kind, expected_kind);
    }
}

#[test]
fn ting_listen_decodes_base64_listen_item_protobuf_and_music_info() {
    use base64::{engine::general_purpose, Engine as _};
    use wechat_protocol::protobuf as p;

    let music_info = p::message(&[
        p::bytes(1, b"Synthetic Song"),
        p::bytes(2, b"Synthetic Artist"),
        p::bytes(
            3,
            b"https://c6.y.qq.com/rsc/fcgi-bin/fcg_pyq_play.fcg?songid=12345",
        ),
        p::bytes(4, b"wx5aa333606550dfd5"),
        p::bytes(5, b"https://i.y.qq.com/v8/playsong.html?songmid=abc"),
        p::bytes(
            9,
            b"https://y.gtimg.cn/music/photo_new/T002R300x300M000abc.jpg",
        ),
        p::uint(15, 245000),
        p::bytes(17, b"abc"),
    ])
    .unwrap();
    let listen_pb = p::message(&[
        p::bytes(1, b"listen_123"),
        p::uint(2, 1),
        p::bytes(
            15,
            b"https://y.gtimg.cn/music/photo_new/T002R300x300M000abc.jpg",
        ),
        p::bytes(102, &music_info),
    ])
    .unwrap();
    let encoded = general_purpose::STANDARD.encode(&listen_pb);
    let xml = format!(
        "<TimelineObject><ContentObject><contentStyle>47</contentStyle><mediaList><media><url>https://example.invalid/cover.jpg</url></media></mediaList><tingListenItem><listenId>listen_123</listenId><listenItem>{encoded}</listenItem></tingListenItem></ContentObject></TimelineObject>"
    );
    let doc = roxmltree::Document::parse(&xml).unwrap();
    let share = super::media::share(&doc).unwrap();
    assert_eq!(share.kind, "ting_listen");
    assert_eq!(share.title, "Synthetic Song");
    assert_eq!(share.subtitle.as_deref(), Some("Synthetic Artist"));
    assert_eq!(
        share.audio_url.as_deref(),
        Some("https://c6.y.qq.com/rsc/fcgi-bin/fcg_pyq_play.fcg?songid=12345")
    );
    assert_eq!(
        share.cover_url.as_deref(),
        Some("https://y.gtimg.cn/music/photo_new/T002R300x300M000abc.jpg")
    );
    assert_eq!(
        share.web_url.as_deref(),
        Some("https://i.y.qq.com/v8/playsong.html?songmid=abc")
    );
    assert_eq!(share.app_id.as_deref(), Some("wx5aa333606550dfd5"));
    assert_eq!(share.duration_ms, Some(245_000));

    let wrapped = encoded
        .as_bytes()
        .chunks(24)
        .map(|chunk| std::str::from_utf8(chunk).unwrap())
        .collect::<Vec<_>>()
        .join("\r\n");
    let wrapped_xml = format!(
        "<TimelineObject><ContentObject><contentStyle>47</contentStyle><tingListenItem><listenId>listen_123</listenId><listenItem>\n{wrapped}\n</listenItem></tingListenItem></ContentObject></TimelineObject>"
    );
    let wrapped_share =
        super::media::share(&roxmltree::Document::parse(&wrapped_xml).unwrap()).unwrap();
    assert_eq!(wrapped_share.kind, "ting_listen");
    assert_eq!(
        wrapped_share.audio_url.as_deref(),
        Some("https://c6.y.qq.com/rsc/fcgi-bin/fcg_pyq_play.fcg?songid=12345")
    );
    assert_eq!(wrapped_share.title, "Synthetic Song");

    let hex_encoded = hex::encode(&listen_pb);
    let hex_xml = format!(
        "<TimelineObject><ContentObject><contentStyle>47</contentStyle><tingListenItem><listenId>listen_123</listenId><listenItem>{hex_encoded}</listenItem></tingListenItem></ContentObject></TimelineObject>"
    );
    let hex_share = super::media::share(&roxmltree::Document::parse(&hex_xml).unwrap()).unwrap();
    assert_eq!(hex_share.kind, "ting_listen");
    assert_eq!(
        hex_share.audio_url.as_deref(),
        Some("https://c6.y.qq.com/rsc/fcgi-bin/fcg_pyq_play.fcg?songid=12345")
    );

    let field_106_music_info = p::message(&[
        p::bytes(1, b"Synthetic 106 Song"),
        p::bytes(2, b"Synthetic 106 Artist"),
        p::bytes(3, b""),
        p::bytes(4, b"wx5aa333606550dfd5"),
        p::bytes(
            5,
            b"http://c.y.qq.com/v8/playsong.html?songmid=001SyntheticMid",
        ),
        p::bytes(8, b"Synthetic Album"),
        p::uint(12, 1_595_433_600),
        p::uint(15, 238_000),
        p::bytes(17, b"getlinkmid_synthetic"),
    ])
    .unwrap();
    let field_106_listen_pb = p::message(&[
        p::bytes(1, b"listen_106"),
        p::uint(2, 1),
        p::bytes(
            15,
            b"https://y.gtimg.cn/music/photo_new/T002R500x500M000synthetic.jpg",
        ),
        p::uint(16, 238_000),
        p::bytes(106, &field_106_music_info),
    ])
    .unwrap();
    let field_106_b64 = general_purpose::STANDARD.encode(&field_106_listen_pb);
    let field_106_xml = format!(
        "<TimelineObject><ContentObject><musicShareItem><mid>getlinkmid_synthetic</mid><mvSingerName>Synthetic 106 Artist</mvSingerName></musicShareItem><tingListenItem><listenItem>{field_106_b64}</listenItem><listenId>listen_106</listenId><type>1</type></tingListenItem><contentStyle>47</contentStyle><title>Synthetic 106 Song</title><description>Synthetic 106 Artist</description><contentUrl>http://c.y.qq.com/v8/playsong.html?songmid=001SyntheticMid</contentUrl><musicShareItem><mid>getlinkmid_synthetic</mid><mvSingerName>Synthetic 106 Artist</mvSingerName></musicShareItem></ContentObject></TimelineObject>"
    );
    let field_106_share =
        super::media::share(&roxmltree::Document::parse(&field_106_xml).unwrap()).unwrap();
    assert_eq!(field_106_share.kind, "ting_listen");
    assert_eq!(field_106_share.album.as_deref(), Some("Synthetic Album"));
    assert_eq!(field_106_share.duration_ms, Some(238_000));
    assert_eq!(
        field_106_share.web_url.as_deref(),
        Some("http://c.y.qq.com/v8/playsong.html?songmid=001SyntheticMid")
    );
    assert_eq!(field_106_share.audio_url, None);
    assert_eq!(
        field_106_share.app_id.as_deref(),
        Some("wx5aa333606550dfd5")
    );

    let music_info_xml = "<TimelineObject><ContentObject><contentStyle>4</contentStyle><music_info><song_name>Info Song</song_name><singer>Info Singer</singer><album_url>https://example.invalid/info_cover.jpg</album_url><music_weburl>https://example.invalid/info_web</music_weburl><music_data_url>https://example.invalid/info.mp3</music_data_url><music_appid>wx8dd6ecd81906fd84</music_appid></music_info></ContentObject></TimelineObject>";
    let doc2 = roxmltree::Document::parse(music_info_xml).unwrap();
    let share2 = super::media::share(&doc2).unwrap();
    assert_eq!(share2.kind, "music");
    assert_eq!(share2.title, "Info Song");
    assert_eq!(share2.subtitle.as_deref(), Some("Info Singer"));
    assert_eq!(
        share2.audio_url.as_deref(),
        Some("https://example.invalid/info.mp3")
    );
    assert_eq!(
        share2.cover_url.as_deref(),
        Some("https://example.invalid/info_cover.jpg")
    );
}

#[test]
fn ordinary_photo_text_video_posts_with_boilerplate_tags_do_not_produce_share_cards() {
    let photo_with_boilerplate = "<TimelineObject><ContentObject><contentStyle>1</contentStyle><mediaList><media><type>2</type><url>https://mmsns.c2c.wechat.com/photo?token=fixture</url></media></mediaList><streamvideo><streamvideourl></streamvideourl><streamvideototaltime>0</streamvideototaltime></streamvideo><finderLive/><finderFeed/><mmreadershare><itemshowtype>0</itemshowtype></mmreadershare></ContentObject><musicInfo/><weappInfo><appUserName></appUserName><pagePath></pagePath><version>0</version></weappInfo><liteApp><appId></appId></liteApp></TimelineObject>";
    let photo_with_nonempty_weapp = "<TimelineObject><ContentObject><contentStyle>1</contentStyle><mediaList><media><type>2</type><url>https://mmsns.c2c.wechat.com/photo?token=fixture</url></media></mediaList></ContentObject><weappInfo><appUserName>gh_source@app</appUserName><pagePath>pages/index</pagePath></weappInfo></TimelineObject>";
    let text_with_boilerplate = "<TimelineObject><ContentObject><contentStyle>2</contentStyle><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><version>0</version></weappInfo></TimelineObject>";
    let video_with_boilerplate = "<TimelineObject><ContentObject><contentStyle>15</contentStyle><mediaList><media><type>6</type><url>https://mmsns.c2c.wechat.com/video?token=fixture</url></media></mediaList><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><version>0</version></weappInfo><liteApp/></TimelineObject>";
    let empty_style_zero = "<TimelineObject><ContentObject><contentStyle>0</contentStyle><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo><finderFeed/><finderLive/><tingListenItem/><noteinfo/><chatbothistory/><mmreadershare><itemshowtype>0</itemshowtype></mmreadershare></ContentObject><musicInfo/><weappInfo><version>0</version></weappInfo><liteApp/></TimelineObject>";
    let omitted_style = "<TimelineObject><ContentObject><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><version>0</version></weappInfo><liteApp/></TimelineObject>";

    for xml in [
        photo_with_boilerplate,
        photo_with_nonempty_weapp,
        text_with_boilerplate,
        video_with_boilerplate,
        empty_style_zero,
        omitted_style,
    ] {
        let doc = roxmltree::Document::parse(xml).unwrap();
        assert!(
            super::media::share(&doc).is_none(),
            "expected no share card for XML: {xml}"
        );
    }

    let article_with_boilerplate = "<TimelineObject><sourceNickName>Fixture Account</sourceNickName><ContentObject><contentStyle>3</contentStyle><title>Fixture Article</title><contentUrl>https://mp.weixin.qq.com/s/fixture</contentUrl><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><appUserName></appUserName><version>0</version></weappInfo><liteApp/></TimelineObject>";
    let article_share =
        super::media::share(&roxmltree::Document::parse(article_with_boilerplate).unwrap())
            .unwrap();
    assert_eq!(article_share.kind, "article");

    let link_with_boilerplate = "<TimelineObject><ContentObject><contentStyle>3</contentStyle><title>Fixture Link</title><contentUrl>https://example.invalid/post</contentUrl><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><appUserName></appUserName><version>0</version></weappInfo><liteApp/></TimelineObject>";
    let link_share =
        super::media::share(&roxmltree::Document::parse(link_with_boilerplate).unwrap()).unwrap();
    assert_eq!(link_share.kind, "link");

    let music_with_boilerplate = "<TimelineObject><ContentObject><contentStyle>4</contentStyle><title>Fixture Song</title><streamvideo><streamvideototaltime>0</streamvideototaltime></streamvideo></ContentObject><weappInfo><version>0</version></weappInfo><liteApp/></TimelineObject>";
    let music_share =
        super::media::share(&roxmltree::Document::parse(music_with_boilerplate).unwrap()).unwrap();
    assert_eq!(music_share.kind, "music");
}

fn parse_test_emoji(raw: &[u8]) -> anyhow::Result<MomentCommentEmoji> {
    let info = wechat_protocol::moments::SnsEmojiInfo::decode(raw)?;
    super::media::parse_comment_emoji(0, raw, &info)
}

#[test]
fn comment_emoji_raw_mobile_record_and_checked_standard_buffer_are_equivalent() {
    let id = "0123456789abcdef0123456789abcdef";
    let inner = [
        p::bytes(1, id.as_bytes()),
        p::bytes(2, b"https://wxapp.tc.qq.com/orig"),
    ]
    .concat();
    for data in [p::buffer(&inner), inner.clone()] {
        let emoji = parse_test_emoji(
            &[
                p::bytes(2, &data),
                p::uint(3, 123),
                p::uint(4, 456),
                p::uint(5, 789),
            ]
            .concat(),
        )
        .unwrap();
        assert_eq!(emoji.md5, id);
        assert_eq!(
            (emoji.width, emoji.height, emoji.size),
            (Some(123), Some(456), Some(789))
        );
        assert_eq!(emoji.url(), Some("https://wxapp.tc.qq.com/orig"));
    }
    let bad = [p::uint(1, 999), p::bytes(2, &inner)].concat();
    assert!(parse_test_emoji(&p::bytes(2, &bad)).is_err());
}

#[test]
fn comment_emoji_requires_matching_metadata_and_separates_external_digest() {
    use wechat_protocol::custom_stickers::CustomStickerMetadata;
    let id = "0123456789abcdef0123456789abcdef";
    let other = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let inner = p::message(&[
        p::bytes(1, other.as_bytes()),
        p::bytes(2, b"https://wxapp.tc.qq.com/mixed"),
    ])
    .unwrap();
    let raw = p::message(&[p::bytes(1, id.as_bytes()), p::bytes(2, &p::buffer(&inner))]).unwrap();
    let mut emoji = parse_test_emoji(&raw).unwrap();
    assert_eq!(emoji.md5, id);
    assert!(emoji.available && emoji.url().is_none());
    let mut meta = CustomStickerMetadata {
        id: id.to_owned(),
        original_url: None,
        thumbnail_url: None,
        raw: [
            p::bytes(8, b"https://wxapp.tc.qq.com/alt"),
            p::bytes(9, other.to_ascii_uppercase().as_bytes()),
        ]
        .concat(),
    };
    assert!(emoji.bind_metadata(&meta));
    assert_eq!(emoji.extern_md5(), Some(other));
    assert!(emoji.extern_url().is_some());
    let json = serde_json::to_string(&emoji).unwrap();
    assert!(!json.contains(other) && !json.contains("wxapp"));
    meta.raw = [
        p::bytes(8, b"https://wxapp.tc.qq.com/alt"),
        p::bytes(9, b"invalid"),
    ]
    .concat();
    assert!(emoji.bind_metadata(&meta));
    assert!(emoji.extern_url().is_none() && emoji.extern_md5().is_none());
    meta.id = other.into();
    assert!(!emoji.bind_metadata(&meta));
    assert!(parse_test_emoji(&[raw, p::bytes(1, id.as_bytes())].concat()).is_err());
}

#[test]
fn md5_only_comment_emoji_is_marked_available() {
    use wechat_protocol::protobuf as p;

    let raw = p::message(&[
        p::bytes(1, b"0123456789abcdef0123456789abcdef"),
        p::uint(3, 120),
        p::uint(4, 120),
    ])
    .unwrap();
    let emoji = parse_test_emoji(&raw).unwrap();
    assert_eq!(emoji.md5, "0123456789abcdef0123456789abcdef");
    assert!(emoji.available);

    let invalid = p::message(&[p::bytes(1, b"not_an_md5")]).unwrap();
    let emoji_invalid = parse_test_emoji(&invalid).unwrap();
    assert!(!emoji_invalid.available);
}

#[test]
fn cover_post_request_and_response_match_wechat_8081() {
    let state = fixture_state();
    let image = MomentUploadedImage {
        url: "https://mmsns.qpic.cn/mmsns/bg_test/0".into(),
        thumb_url: "https://mmsns.qpic.cn/mmsns/bg_test/150".into(),
        width: 1080,
        height: 960,
        total_size: 204800,
    };
    let raw_req = cover_post_request(&state, &image, 1_700_000_123).unwrap();
    let fields = p::decode(&raw_req).unwrap();
    assert_eq!(p::scalar(&fields, 8).unwrap(), 1);
    let xml = String::from_utf8(p::unbuffer(p::data(&fields, 2).unwrap()).unwrap()).unwrap();
    assert!(xml.contains("<contentStyle>7</contentStyle>"));
    assert!(xml.contains("<snsCoverOffset>0</snsCoverOffset>"));
    assert!(xml.contains("https://mmsns.qpic.cn/mmsns/bg_test/0"));

    let obj = p::message(&[p::uint(1, 555666777)]).unwrap();
    let resp = p::message(&[
        p::bytes(1, &p::message(&[p::uint(1, 0)]).unwrap()),
        p::bytes(2, &obj),
    ])
    .unwrap();
    assert_eq!(decode_cover_post_response(&resp).unwrap().as_deref(), Some("555666777"));
}

#[test]
fn swapped_moments_coordinates_are_reordered_only_when_latitude_is_impossible() {
    let parse = |lat: &str, lng: &str| {
        let xml = format!(
            "<TimelineObject><location city=\"City\" poiName=\"Place\" latitude=\"{lat}\" longitude=\"{lng}\"/></TimelineObject>"
        );
        let doc = roxmltree::Document::parse(&xml).unwrap();
        parse_location_element(&doc).unwrap()
    };
    let swapped = parse("116.38405", "39.913345");
    assert_eq!(swapped.latitude, Some(39.913345));
    assert_eq!(swapped.longitude, Some(116.38405));

    let west = parse("-122.25", "37.5");
    assert_eq!(west.latitude, Some(37.5));
    assert_eq!(west.longitude, Some(-122.25));

    let normal = parse("39.913345", "116.38405");
    assert_eq!(normal.latitude, Some(39.913345));
    assert_eq!(normal.longitude, Some(116.38405));

    let invalid = parse("200.5", "39.5");
    assert_eq!(invalid.latitude, None);
    assert_eq!(invalid.longitude, Some(39.5));
}
