use super::*;
use crate::protobuf as p;

#[tokio::test]
async fn favorites_replace_note_rechecks_prior_and_never_adds_or_replays() {
    use crate::favorites::{
        note_revision::tests::{
            layout_plan, layout_prior, location_layout_plan, location_layout_prior, plan, prior,
            pure_layout_plan, pure_layout_prior, retained_voice_account_plan,
            retained_voice_account_prior, todo_plan, todo_prior, RETAINED_VOICE,
        },
        Detail, NoteRegistration,
    };
    let state = client().export_account_state().unwrap();
    let owner = &state.own_username;
    let encode_detail = |detail: &Detail| {
        let item = p::message(&[
            p::uint(1, detail.id.into()),
            p::uint(2, 0),
            p::bytes(3, &detail.content),
            p::uint(4, u64::from(detail.deleted)),
            p::uint(5, detail.updated.into()),
            p::uint(6, detail.sequence.into()),
        ])
        .unwrap();
        p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &item)]).unwrap()
    };
    let accepted = [10, 2, 8, 0];
    let rejected = p::bytes(1, &p::uint(1, (-435_i64) as u64));
    for case in [
        "confirmed",
        "stale",
        "changed",
        "rejected",
        "revoked",
        "layout_confirmed",
        "layout_changed",
        "pure_layout_confirmed",
        "pure_layout_partial_summary",
        "todo_confirmed",
        "todo_unchanged_seq",
        "todo_stale",
        "location_confirmed",
        "location_stale",
        "location_changed",
        "voice_confirmed",
        "voice_stale",
        "voice_changed",
    ] {
        let stale = matches!(
            case,
            "stale" | "todo_stale" | "location_stale" | "voice_stale"
        );
        let (approved, plan) = if case.starts_with("voice_") {
            let approved = retained_voice_account_prior(owner);
            let plan = retained_voice_account_plan(&approved, owner);
            (approved, plan)
        } else if case.starts_with("location_") {
            let approved = location_layout_prior(owner);
            let plan = location_layout_plan(&approved, owner);
            (approved, plan)
        } else if case.starts_with("todo_") {
            let approved = todo_prior(owner);
            let plan = todo_plan(&approved, owner);
            (approved, plan)
        } else if case.starts_with("pure_layout_") {
            let approved = pure_layout_prior(owner);
            let plan = pure_layout_plan(&approved, owner);
            (approved, plan)
        } else if case.starts_with("layout_") {
            let approved = layout_prior(owner);
            let plan = layout_plan(&approved, owner);
            (approved, plan)
        } else {
            let approved = prior(owner, "");
            let plan = plan(&approved, owner);
            (approved, plan)
        };
        let encoded = plan.encode(&[], owner, &state.device.device_id).unwrap();
        let request = p::decode(&encoded).unwrap();
        let new_xml = p::data(&request, 7).unwrap().to_vec();
        let readback = Detail {
            id: approved.id,
            sequence: approved.sequence + u32::from(case != "todo_unchanged_seq"),
            updated: approved.updated + 1,
            deleted: false,
            content: match case {
                "changed" => approved.content.clone(),
                "layout_changed" => String::from_utf8(new_xml.clone())
                    .unwrap()
                    .replace("fixture.preview", "fixture.changed")
                    .into_bytes(),
                "pure_layout_partial_summary" => String::from_utf8(new_xml.clone())
                    .unwrap()
                    .replace("</version>", "</version><desc>unexpected</desc>")
                    .into_bytes(),
                "location_changed" => {
                    let original = std::str::from_utf8(&new_xml).unwrap();
                    assert!(original.contains("<scale>"));
                    original.replacen("<scale>", "<scale>9", 1).into_bytes()
                }
                "voice_changed" => {
                    let original = std::str::from_utf8(&new_xml).unwrap();
                    assert!(original.contains(RETAINED_VOICE));
                    original
                        .replacen(
                            "<cdn_dataurl>fixture.old-voice</cdn_dataurl>",
                            "<cdn_dataurl>fixture.tampered-voice</cdn_dataurl>",
                            1,
                        )
                        .into_bytes()
                }
                _ => new_xml.clone(),
            },
        };
        let query = if case == "voice_stale" {
            // Same original XML and ID but the signed version no longer
            // matches the reviewed item, so no mutation may be handed off.
            encode_detail(&Detail {
                id: approved.id,
                sequence: approved.sequence + 1,
                updated: approved.updated,
                deleted: false,
                content: approved.content.clone(),
            })
        } else if stale {
            encode_detail(&readback)
        } else {
            encode_detail(&approved)
        };
        let mut replies = Vec::new();
        if case != "revoked" {
            replies.push(Ok(synthetic_business_reply(&state, 402, b"", &query)));
        }
        if !stale && case != "revoked" {
            let ack = if case == "rejected" {
                &rejected[..]
            } else {
                &accepted[..]
            };
            replies.push(Ok(synthetic_business_reply(&state, 426, b"", ack)));
            if case != "rejected" {
                replies.push(Ok(synthetic_business_reply(
                    &state,
                    402,
                    b"",
                    &encode_detail(&readback),
                )));
            }
        }
        let (client, http, _, _) = scoped_fixture(replies, false);
        let result = client
            .favorite_replace_note_guarded(plan, move || {
                anyhow::ensure!(case != "revoked", "revoked");
                Ok(())
            })
            .await;
        match case {
            "confirmed"
            | "layout_confirmed"
            | "pure_layout_confirmed"
            | "todo_confirmed"
            | "location_confirmed"
            | "voice_confirmed" => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::Confirmed { id: approved.id }
                )
            }
            "changed"
            | "layout_changed"
            | "pure_layout_partial_summary"
            | "todo_unchanged_seq"
            | "location_changed"
            | "voice_changed" => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::AwaitingReadback { id: approved.id }
                );
            }
            "rejected" => assert_eq!(
                result
                    .unwrap_err()
                    .downcast_ref::<crate::ServiceRejected>()
                    .unwrap()
                    .code,
                -435
            ),
            _ => assert!(result.is_err(), "{case}"),
        }
        let packets = http.seen_packets.lock().unwrap();
        let sent = packets
            .iter()
            .map(|packet| crate::business::split(packet).unwrap())
            .collect::<Vec<_>>();
        let exact = match case {
            "revoked" => vec![],
            "stale" | "todo_stale" | "location_stale" | "voice_stale" => vec![402],
            "rejected" => vec![402, 426],
            _ => vec![402, 426, 402],
        };
        assert_eq!(
            sent.iter().map(|request| request.cgi).collect::<Vec<_>>(),
            exact,
            "{case}"
        );
        for request in sent {
            let fields =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&fields).unwrap();
            if request.cgi == 426 {
                assert_eq!(p::scalar(&fields, 2).unwrap(), u64::from(approved.id));
                assert_eq!(p::data(&fields, 7).unwrap(), new_xml);
                if case.starts_with("layout_") {
                    let revised = std::str::from_utf8(&new_xml).unwrap();
                    assert!(
                        revised.find("fixture.video").unwrap()
                            < revised.find("fixture.added").unwrap()
                    );
                    assert!(
                        revised.find("fixture.added_thumb").unwrap()
                            < revised.find("fixture.media").unwrap()
                    );
                    assert!(!revised.contains("fixture.removed"));
                } else if case.starts_with("pure_layout_") {
                    let revised = std::str::from_utf8(&new_xml).unwrap();
                    assert!(
                        revised.find("fixture.video").unwrap()
                            < revised.find("fixture.media").unwrap()
                    );
                    assert!(
                        !revised.contains("<desc")
                            && !revised.contains("<datadesc")
                            && !revised.contains("fixture.removed")
                    );
                } else if case.starts_with("todo_") {
                    let revised = std::str::from_utf8(&new_xml).unwrap();
                    assert!(revised.contains("<cdn_dataurl>fixture.toggle</cdn_dataurl>"));
                    assert!(revised.contains("dataid='33333333333333333333333333333333'"));
                    assert!(revised.contains("<tag>preserve &amp; exactly</tag>"));
                    assert!(!revised.contains("wn-todo"));
                } else if case.starts_with("location_") {
                    let revised = std::str::from_utf8(&new_xml).unwrap();
                    assert_eq!(revised.matches("<locitem>").count(), 2);
                    assert_eq!(revised.matches("<cdn_dataurl>").count(), 1);
                    assert!(revised.contains("<cdn_dataurl>fixture.location-layout</cdn_dataurl>"));
                    assert!(!revised.contains("<desc>") && !revised.contains("cdn_thumb"));
                } else if case.starts_with("voice_") {
                    let original = std::str::from_utf8(&approved.content).unwrap();
                    let revised = std::str::from_utf8(&new_xml).unwrap();
                    assert_eq!(original.matches(RETAINED_VOICE).count(), 1);
                    assert_eq!(revised.matches(RETAINED_VOICE).count(), 1);
                    assert!(revised.contains("<desc>after &amp; reviewed</desc>"));
                    assert!(revised.contains("<cdn_dataurl>fixture.new-document</cdn_dataurl>"));
                    assert!(!revised.contains("<cdn_dataurl>fixture.old</cdn_dataurl>"));
                    assert!(!revised.contains("fixture.tampered-voice"));
                }
            } else {
                assert_eq!(p::data(&fields, 3).unwrap(), [42]);
            }
        }
    }
}

#[tokio::test]
async fn favorites_account_read_runs_400_then_402_and_continues_400() {
    let initial = client().export_account_state().unwrap();
    let first = [
        8, 0, 18, 23, 8, 1, 18, 19, 8, 200, 1, 18, 14, 8, 10, 18, 10, 8, 42, 16, 1, 24, 0, 32, 50,
        40, 3, 26, 5, 8, 1, 18, 1, 7, 32, 1,
    ];
    let detail = [
        10, 2, 8, 0, 16, 1, 26, 13, 8, 42, 16, 0, 26, 3, b'x', b'm', b'l', 40, 50, 48, 3,
    ];
    let final_page = [8, 0, 18, 2, 8, 0, 26, 5, 8, 1, 18, 1, 8, 32, 0];
    let replies = [
        (400, &first[..]),
        (402, &detail[..]),
        (400, &final_page[..]),
    ]
    .map(|(cgi, raw)| Ok(synthetic_business_reply(&initial, cgi, b"", raw)));
    let (client, http, _, _) = scoped_fixture(replies.into(), false);

    let first = client
        .favorites_delta_guarded(vec![], || Ok(()))
        .await
        .unwrap();
    assert!(first.more && first.changes.len() == 1);
    let ids = first.changes.iter().map(|item| item.id).collect::<Vec<_>>();
    let details = client
        .favorites_details_guarded(ids, || Ok(()))
        .await
        .unwrap();
    assert_eq!(details[0].id, 42);
    let end = client
        .favorites_delta_guarded(first.next_key, || Ok(()))
        .await
        .unwrap();
    assert!(!end.more && end.changes.is_empty());
    assert_eq!(end.next_key, [8]);
    assert_eq!(
        *http.seen_paths.lock().unwrap(),
        [
            "/cgi-bin/micromsg-bin/favsync",
            "/cgi-bin/micromsg-bin/batchgetfavitem",
            "/cgi-bin/micromsg-bin/favsync",
        ]
    );
    let packets = http.seen_packets.lock().unwrap();
    let requests = packets
        .iter()
        .map(|packet| {
            let e = crate::business::split(packet).unwrap();
            (
                e.cgi,
                crate::crypto::envelope_open(&e.payload, &initial.request_key, b"").unwrap(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(
        requests.iter().map(|v| v.0).collect::<Vec<_>>(),
        [400, 402, 400]
    );
    let first = p::decode(&requests[0].1).unwrap();
    let detail = p::decode(&requests[1].1).unwrap();
    let last = p::decode(&requests[2].1).unwrap();
    assert!(p::unbuffer(p::data(&first, 3).unwrap()).unwrap().is_empty());
    assert_eq!(p::data(&detail, 3).unwrap(), [42]);
    assert_eq!(
        p::data(&detail, 1).unwrap(),
        crate::wire::base_request(&initial.device, initial.uin, 0).unwrap()
    );
    assert_eq!(p::unbuffer(p::data(&last, 3).unwrap()).unwrap(), [7]);
    assert_eq!(
        client.export_account_state().unwrap().key_info,
        initial.key_info
    );
}

#[tokio::test]
async fn favorites_account_rejects_revoked_scope_before_transport() {
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorites_delta_guarded(vec![], || anyhow::bail!("scope ended"))
        .await
        .is_err());
    assert!(client
        .favorites_details_guarded(vec![42], || anyhow::bail!("scope ended"))
        .await
        .is_err());
    assert!(http.seen_paths.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_write_uses_exact_routes_and_refuses_mismatched_delete_receipt() {
    use crate::favorites::Write;
    let initial = client().export_account_state().unwrap();
    let accepted_delete = [10, 2, 8, 0, 16, 1, 26, 4, 8, 0, 16, 42];
    let wrong_delete = [10, 2, 8, 0, 16, 1, 26, 4, 8, 0, 16, 43];
    let tag_reply = [10, 2, 8, 0];
    let add_reply = [10, 2, 8, 0, 16, 44];
    let responses = [
        (403, &accepted_delete[..]),
        (426, &tag_reply[..]),
        (401, &add_reply[..]),
        (403, &wrong_delete[..]),
        (426, &tag_reply[..]),
    ]
    .map(|(cgi, raw)| Ok(synthetic_business_reply(&initial, cgi, b"", raw)));
    let (client, http, _, _) = scoped_fixture(responses.into(), false);

    assert_eq!(
        client
            .favorite_write_guarded(Write::Delete { id: 42 }, || Ok(()))
            .await
            .unwrap(),
        42
    );
    assert_eq!(
        client
            .favorite_write_guarded(
                Write::Tags {
                    id: 42,
                    tags: vec!["A&B".into()]
                },
                || Ok(())
            )
            .await
            .unwrap(),
        42
    );
    assert_eq!(
        client
            .favorite_write_guarded(
                Write::SaveText {
                    client_id: "23041200".into(),
                    text: "<note>".into(),
                    created: 1_700_000_000,
                },
                || Ok(())
            )
            .await
            .unwrap(),
        44
    );
    assert!(client
        .favorite_write_guarded(Write::Delete { id: 42 }, || Ok(()))
        .await
        .is_err());
    let revised = r#"<favitem type="1" version="2"><desc>changed</desc></favitem>"#;
    assert_eq!(
        client
            .favorite_write_guarded(
                Write::EditText {
                    id: 42,
                    revised_xml: revised.into()
                },
                || Ok(())
            )
            .await
            .unwrap(),
        42
    );
    assert_eq!(
        *http.seen_paths.lock().unwrap(),
        [
            "/cgi-bin/micromsg-bin/batchdelfavitem",
            "/cgi-bin/micromsg-bin/modfavitem",
            "/cgi-bin/micromsg-bin/addfavitem",
            "/cgi-bin/micromsg-bin/batchdelfavitem",
            "/cgi-bin/micromsg-bin/modfavitem",
        ]
    );
    let packets = http.seen_packets.lock().unwrap();
    let body = |index: usize, cgi: u64| {
        let e = crate::business::split(&packets[index]).unwrap();
        assert_eq!(e.cgi, cgi);
        let bytes = crate::crypto::envelope_open(&e.payload, &initial.request_key, b"").unwrap();
        p::decode(&bytes).unwrap()
    };
    let delete = body(0, 403);
    assert_eq!(p::scalar(&delete, 2).unwrap(), 1);
    assert_eq!(p::data(&delete, 3).unwrap(), [42]);
    let tag_edit = body(1, 426);
    assert_eq!(p::scalar(&tag_edit, 2).unwrap(), 42);
    assert_eq!(p::data(&tag_edit, 4).unwrap(), [8, 4, 16, 0]);
    assert_eq!(p::scalar(&tag_edit, 5).unwrap(), 1);
    let fragment = p::decode(p::data(&tag_edit, 6).unwrap()).unwrap();
    assert_eq!(p::data(&fragment, 1).unwrap(), b"favitem.taglist");
    assert_eq!(p::data(&fragment, 3).unwrap(), b"<tag>A&amp;B</tag>");
    assert_eq!(p::scalar(&fragment, 4).unwrap(), 1);
    let saved = body(2, 401);
    assert_eq!(p::data(&saved, 2).unwrap(), b"23041200");
    assert_eq!(p::scalar(&saved, 3).unwrap(), 1);
    assert_eq!(p::scalar(&saved, 4).unwrap(), 6);
    // Assert the two string slots individually so a swapped pair cannot
    // pass when the fixture returns a successful add reply.
    assert_eq!(p::data(&saved, 5).unwrap(), b"23041200");
    let text_xml = std::str::from_utf8(p::data(&saved, 6).unwrap()).unwrap();
    assert!(text_xml.starts_with(r#"<favitem type="1" version="1">"#));
    assert!(text_xml.contains("<desc>&lt;note&gt;</desc>"));
    assert!(text_xml.contains("<sourceid>23041200</sourceid>"));
    let edited = body(4, 426);
    assert_eq!(p::data(&edited, 4).unwrap(), [8, 1, 16, 0]);
    assert_eq!(p::scalar(&edited, 5).unwrap(), 0);
    assert_eq!(p::data(&edited, 7).unwrap(), revised.as_bytes());
    assert_eq!(packets.len(), 5);
}

#[tokio::test]
async fn favorites_single_delete_ack_uses_only_sync_for_explicit_newer_tombstone() {
    use crate::favorites::Write;

    const ID: u32 = 42;
    const OTHER: u32 = 77;
    const REVIEWED_SEQUENCE: u32 = 7;
    const DELETE_PATH: &str = "/cgi-bin/micromsg-bin/batchdelfavitem";
    const SYNC_PATH: &str = "/cgi-bin/micromsg-bin/favsync";
    let initial = client().export_account_state().unwrap();
    let ack = p::message(&[
        p::bytes(1, &[8, 0]),
        p::uint(2, 1),
        p::bytes(
            3,
            &p::message(&[p::uint(1, 0), p::uint(2, ID.into())]).unwrap(),
        ),
    ])
    .unwrap();
    let page = |cursor: u8, changes: &[(u32, u32, u32)]| {
        let mut list = vec![p::uint(1, changes.len() as u64)];
        for &(id, sequence, flags) in changes {
            let meta = p::message(&[
                p::uint(1, id.into()),
                p::uint(2, 1),
                p::uint(3, flags.into()),
                p::uint(4, 50),
                p::uint(5, sequence.into()),
            ])
            .unwrap();
            let command = p::message(&[p::uint(1, 200), p::bytes(2, &p::buffer(&meta))]).unwrap();
            list.push(p::bytes(2, &command));
        }
        p::message(&[
            p::uint(1, 0),
            p::bytes(2, &p::message(&list).unwrap()),
            p::bytes(3, &p::buffer(&[cursor])),
            p::uint(4, 0),
        ])
        .unwrap()
    };
    let scripts = [
        (403, ack),
        (400, page(2, &[])),
        (400, page(3, &[(OTHER, 20, 1)])),
        (400, page(4, &[(ID, REVIEWED_SEQUENCE, 1)])),
        (400, page(5, &[(ID, REVIEWED_SEQUENCE + 1, 2)])),
        (400, page(6, &[(ID, REVIEWED_SEQUENCE + 2, 3)])),
    ];
    let replies = scripts
        .iter()
        .map(|(cgi, raw)| Ok(synthetic_business_reply(&initial, *cgi, b"", raw)))
        .collect();
    let (client, http, _, _) = scoped_fixture(replies, false);
    assert_eq!(
        client
            .favorite_write_guarded(Write::Delete { id: ID }, || Ok(()))
            .await
            .unwrap(),
        ID
    );
    // An exact positive 403 receipt returns the ID; it is not itself a
    // tombstone, and it did not trigger an implicit detail lookup.
    assert_eq!(http.seen_paths.lock().unwrap().as_slice(), [DELETE_PATH]);

    let mut cursor = vec![1];
    for next in 2..=6 {
        let result = client
            .favorites_delta_guarded(cursor, || Ok(()))
            .await
            .unwrap();
        assert!(!result.more);
        assert_eq!(result.next_key, [next]);
        let rows = result
            .changes
            .iter()
            .map(|item| (item.id, item.sequence, item.deleted))
            .collect::<Vec<_>>();
        let expected: &[(u32, u32, bool)] = match next {
            2 => &[],
            3 => &[(OTHER, 20, true)],
            4 => &[(ID, REVIEWED_SEQUENCE, true)],
            5 => &[(ID, REVIEWED_SEQUENCE + 1, false)],
            6 => &[(ID, REVIEWED_SEQUENCE + 2, true)],
            _ => unreachable!(),
        };
        assert_eq!(rows, expected);
        assert_eq!(
            result
                .changes
                .iter()
                .any(|item| { item.id == ID && item.sequence > REVIEWED_SEQUENCE && item.deleted }),
            next == 6
        );
        cursor = result.next_key;
    }

    assert_eq!(
        http.seen_paths.lock().unwrap().as_slice(),
        [
            DELETE_PATH,
            SYNC_PATH,
            SYNC_PATH,
            SYNC_PATH,
            SYNC_PATH,
            SYNC_PATH
        ]
    );
    assert!(http.responses.lock().unwrap().is_empty());
    let packets = http.seen_packets.lock().unwrap();
    assert_eq!(packets.len(), scripts.len());
    for (index, packet) in packets.iter().enumerate() {
        let request = crate::business::split(packet).unwrap();
        assert_eq!(request.cgi, scripts[index].0);
        let raw =
            crate::crypto::envelope_open(&request.payload, &initial.request_key, b"").unwrap();
        let fields = p::decode(&raw).unwrap();
        if index == 0 {
            assert_eq!(p::scalar(&fields, 2).unwrap(), 1);
            assert_eq!(p::data(&fields, 3).unwrap(), p::varint(ID.into()));
        } else {
            assert_eq!(p::scalar(&fields, 1).unwrap(), 1);
            assert_eq!(
                p::unbuffer(p::data(&fields, 3).unwrap()).unwrap(),
                [index as u8]
            );
        }
    }
}

#[tokio::test]
async fn favorites_confirm_single_update_reads_exact_id_once_and_never_resubmits() {
    use crate::favorites::{NoteRegistration, Write};
    use std::sync::atomic::AtomicUsize;

    const ID: u32 = 42;
    const SEQUENCE: u32 = 7;
    const TEXT: &str = "<favitem type='1' version='4'><desc>A &amp; B</desc><source sourcetype='6'><fromusr>owner</fromusr></source></favitem>";
    const LINK: &str = "<favitem type='5' version='5'><title>Site</title><source><link>https://example.com/</link></source><weburlitem><pagetitle>Site</pagetitle><clean_url>https://example.com/</clean_url></weburlitem></favitem>";
    const TAGS: &str =
        "<favitem type='1'><taglist><tag>Alpha</tag><tag>B &amp; C</tag></taglist></favitem>";
    const TAGS_PATH: &str = "/cgi-bin/micromsg-bin/modfavitem";
    const DETAIL_PATH: &str = "/cgi-bin/micromsg-bin/batchgetfavitem";
    let state = client().export_account_state().unwrap();
    let accepted = p::bytes(1, &[8, 0]);
    let refused = p::bytes(1, &p::int32(1, -435));
    for case in [
        "text_formatting",
        "text_space",
        "text_element_order",
        "text_namespace",
        "text_mixed_space",
        "text_preserved_space",
        "link",
        "link_partial",
        "tags",
        "tags_reordered",
        "tags_unresolved",
        "same_sequence",
        "foreign",
        "tombstone",
        "empty",
        "malformed",
        "timeout",
        "refused",
        "malformed_ack",
        "revoked_after_ack",
        "revoked_after_read",
        "revoked_before_write",
        "unsupported",
        "zero_sequence",
        "max_sequence",
    ] {
        let expected_text = match case {
            "text_mixed_space" => TEXT.replace(
                "<fromusr>owner</fromusr>",
                "x<fromusr>owner</fromusr> <scope>owned</scope>",
            ),
            "text_preserved_space" => TEXT.replace(
                "<source sourcetype='6'>",
                "<source sourcetype='6' xml:space='preserve'> ",
            ),
            _ => TEXT.to_owned(),
        };
        let update = match case {
            "link" | "link_partial" => Write::EditLink {
                id: ID,
                revised_xml: LINK.to_owned(),
            },
            "tags" | "tags_reordered" | "tags_unresolved" => Write::Tags {
                id: ID,
                tags: vec!["Alpha".into(), "B & C".into()],
            },
            "unsupported" => Write::Delete { id: ID },
            _ => Write::EditText {
                id: ID,
                revised_xml: expected_text.clone(),
            },
        };
        let content = match case {
            "text_formatting" => "<favitem version=\"4\" type=\"1\">\n<desc>A &#38; B</desc>\t<source sourcetype=\"6\">\n<fromusr>owner</fromusr>\n</source>\n</favitem>".to_owned(),
            "text_space" => TEXT.replace("A &amp; B", " A &amp; B"),
            "text_element_order" => "<favitem type='1' version='4'><source sourcetype='6'><fromusr>owner</fromusr></source><desc>A &amp; B</desc></favitem>".to_owned(),
            "text_namespace" => TEXT.replace("<source ", "<source xmlns:x='https://example.com/ns' "),
            "text_mixed_space" => expected_text.replace("</fromusr> ", "</fromusr>"),
            "text_preserved_space" => expected_text.replace("preserve'> ", "preserve'>"),
            "link" => LINK.to_owned(),
            "link_partial" => LINK.replace("<clean_url>https://example.com/", "<clean_url>https://example.com/other"),
            "tags" => TAGS.to_owned(),
            "tags_reordered" => TAGS.replace("<tag>Alpha</tag><tag>B &amp; C</tag>", "<tag>B &amp; C</tag><tag>Alpha</tag>"),
            "tags_unresolved" => TAGS.replace("</favitem>", "<tagidlist><tagid>6</tagid></tagidlist></favitem>"),
            _ => TEXT.to_owned(),
        };
        let item = p::message(&[
            p::uint(1, u64::from(ID) + u64::from(case == "foreign")),
            p::uint(2, 0),
            p::bytes(3, content.as_bytes()),
            p::uint(4, u64::from(case == "tombstone")),
            p::uint(6, u64::from(SEQUENCE) + u64::from(case != "same_sequence")),
        ])
        .unwrap();
        let proof = match case {
            "empty" => p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 0)]).unwrap(),
            "malformed" => vec![0],
            _ => p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &item)]).unwrap(),
        };
        let can_write = !matches!(
            case,
            "unsupported" | "zero_sequence" | "max_sequence" | "revoked_before_write"
        );
        let can_read =
            can_write && !matches!(case, "refused" | "malformed_ack" | "revoked_after_ack");
        let mut responses = Vec::new();
        if can_write {
            let ack = match case {
                "refused" => refused.as_slice(),
                "malformed_ack" => &[0],
                _ => accepted.as_slice(),
            };
            responses.push(Ok(synthetic_business_reply(&state, 426, b"", ack)));
        }
        if can_read {
            responses.push(if case == "timeout" {
                Err(crate::transport::TransportError::Timeout.into())
            } else {
                Ok(synthetic_business_reply(&state, 402, b"", &proof))
            });
        }
        // An unexpected extra request must be observable, even for a failed read.
        responses.push(Ok(synthetic_business_reply(&state, 402, b"", &proof)));
        let (client, http, _, _) = scoped_fixture(responses, false);
        let scoped_http = http.clone();
        let handoffs = Arc::new(AtomicUsize::new(0));
        let mark = handoffs.clone();
        let outcome = client
            .favorite_confirm_update_guarded(
                update,
                match case {
                    "zero_sequence" => 0,
                    "max_sequence" => u32::MAX,
                    _ => SEQUENCE,
                },
                move || {
                    mark.fetch_add(1, Ordering::SeqCst);
                    Ok(())
                },
                move || {
                    let seen = scoped_http.seen_paths.lock().unwrap().len();
                    anyhow::ensure!(
                        case != "revoked_before_write"
                            && (case != "revoked_after_ack" || seen == 0)
                            && (case != "revoked_after_read" || seen < 2),
                        "Review ended"
                    );
                    Ok(())
                },
            )
            .await;
        if !can_write || case == "malformed_ack" {
            assert!(outcome.is_err(), "{case}");
        } else if case == "refused" {
            assert_eq!(
                crate::ServiceRejected::find(&outcome.unwrap_err()).map(|error| error.code),
                Some(-435)
            );
        } else {
            let expected = if matches!(case, "text_formatting" | "link" | "tags") {
                NoteRegistration::Confirmed { id: ID }
            } else {
                NoteRegistration::AwaitingReadback { id: ID }
            };
            assert_eq!(outcome.unwrap(), expected, "{case}");
        }
        assert_eq!(
            handoffs.load(Ordering::SeqCst),
            usize::from(can_write),
            "{case}"
        );
        assert_eq!(http.responses.lock().unwrap().len(), 1, "{case}");
        // This fixture decodes paths only when a response is available; the
        // consumed timeout entry above still proves one read attempt.
        let expected_paths = if can_read && case != "timeout" {
            &[TAGS_PATH, DETAIL_PATH][..]
        } else if can_write {
            &[TAGS_PATH][..]
        } else {
            &[]
        };
        assert_eq!(
            http.seen_paths.lock().unwrap().as_slice(),
            expected_paths,
            "{case}"
        );
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), expected_paths.len(), "{case}");
        for (index, packet) in packets.iter().enumerate() {
            let request = crate::business::split(packet).unwrap();
            assert_eq!(request.cgi, if index == 0 { 426 } else { 402 }, "{case}");
            let raw =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&raw).unwrap();
            if index == 0 {
                assert_eq!(p::scalar(&fields, 2).unwrap(), u64::from(ID), "{case}");
            } else {
                assert_eq!(p::scalar(&fields, 2).unwrap(), 1, "{case}");
                assert_eq!(
                    p::data(&fields, 3).unwrap(),
                    p::varint(u64::from(ID)),
                    "{case}"
                );
            }
        }
    }
}

#[tokio::test]
async fn favorites_batch_delete_rechecks_exact_selection_and_reports_only_complete_receipt() {
    use std::sync::atomic::AtomicUsize;
    const GET: &str = "/cgi-bin/micromsg-bin/batchgetfavitem";
    const DELETE: &str = "/cgi-bin/micromsg-bin/batchdelfavitem";
    let state = client().export_account_state().unwrap();
    let detail = |id, sequence, deleted| {
        let item = p::message(&[
            p::uint(1, id),
            p::uint(2, 0),
            p::uint(4, deleted),
            p::uint(6, sequence),
        ])
        .unwrap();
        p::bytes(3, &item)
    };
    let outcome = |id, ret| {
        let item = p::message(&[p::int32(1, ret), p::uint(2, id)]).unwrap();
        p::bytes(3, &item)
    };
    for case in [
        "reordered_ok",
        "partial",
        "all_declined",
        "stale",
        "deleted",
        "preflight_wrong_id",
        "rejected",
        "missing_result",
        "wrong_count",
        "foreign_result",
        "duplicate_result",
        "ambiguous_id",
        "missing_status",
        "invalid_signed_status",
        "revoked_before_read",
        "revoked_after_read",
        "revoked_at_handoff",
        "revoked_after_write",
    ] {
        let snapshot = p::message(&[
            p::bytes(1, &p::int32(1, 0)),
            p::uint(2, 2),
            detail(
                if case == "preflight_wrong_id" {
                    301
                } else {
                    300
                },
                if case == "stale" { 8 } else { 9 },
                u64::from(case == "deleted"),
            ),
            detail(42, 7, 0),
        ])
        .unwrap();
        let common = p::bytes(1, &p::int32(1, if case == "rejected" { -435 } else { 0 }));
        let result_count = p::uint(2, if case == "wrong_count" { 1 } else { 2 });
        let record_300 = match case {
            "partial" => outcome(300, -435),
            "all_declined" => outcome(300, 12),
            "foreign_result" => outcome(301, 0),
            "duplicate_result" => outcome(42, 0),
            "ambiguous_id" => p::bytes(
                3,
                &p::message(&[p::int32(1, 0), p::uint(2, 300), p::uint(2, 300)]).unwrap(),
            ),
            "missing_status" => p::bytes(3, &p::uint(2, 300)),
            "invalid_signed_status" => p::bytes(
                3,
                &p::message(&[p::uint(1, u64::from(u32::MAX)), p::uint(2, 300)]).unwrap(),
            ),
            _ => outcome(300, 0),
        };
        let record_42 = outcome(42, if case == "all_declined" { -435 } else { 0 });
        let response = match case {
            "rejected" => common,
            "missing_result" => p::message(&[common, result_count, record_42]).unwrap(),
            _ => p::message(&[common, result_count, record_300, record_42]).unwrap(),
        };
        let (client, http, _, _) = scoped_fixture(
            vec![
                Ok(synthetic_business_reply(&state, 402, b"", &snapshot)),
                Ok(synthetic_business_reply(&state, 403, b"", &response)),
            ],
            false,
        );
        let scoped_http = http.clone();
        let handoffs = Arc::new(AtomicUsize::new(0));
        let count_handoff = handoffs.clone();
        let result = client
            .favorite_delete_batch_guarded(
                vec![(42, 7), (300, 9)],
                move || {
                    count_handoff.fetch_add(1, Ordering::SeqCst);
                    anyhow::ensure!(case != "revoked_at_handoff", "review revoked");
                    Ok(())
                },
                move || {
                    let sent = scoped_http.seen_paths.lock().unwrap().len();
                    anyhow::ensure!(
                        case != "revoked_before_read"
                            && (case != "revoked_after_read" || sent == 0)
                            && (case != "revoked_after_write" || sent < 2),
                        "review revoked"
                    );
                    Ok(())
                },
            )
            .await;
        let (paths, handoff_count): (&[&str], usize) = match case {
            "reordered_ok" => {
                assert_eq!(result.unwrap(), Some(vec![(42, true), (300, true)]));
                (&[GET, DELETE], 1)
            }
            "partial" => {
                assert_eq!(result.unwrap(), Some(vec![(42, true), (300, false)]));
                (&[GET, DELETE], 1)
            }
            "all_declined" => {
                assert_eq!(result.unwrap(), Some(vec![(42, false), (300, false)]));
                (&[GET, DELETE], 1)
            }
            "stale" | "deleted" => {
                assert_eq!(result.unwrap(), None);
                (&[GET], 0)
            }
            "preflight_wrong_id" | "revoked_after_read" => {
                assert!(result.is_err(), "{case}");
                (&[GET], 0)
            }
            "revoked_before_read" => {
                assert!(result.is_err());
                (&[], 0)
            }
            "revoked_at_handoff" => {
                assert!(result.is_err());
                (&[GET], 1)
            }
            "rejected" => {
                let error = result.unwrap_err();
                let rejected = crate::ServiceRejected::find(&error).unwrap();
                assert_eq!(rejected.service, crate::Service::Favorites);
                assert_eq!(rejected.code, -435);
                (&[GET, DELETE], 1)
            }
            _ => {
                assert!(
                    crate::ServiceRejected::find(&result.unwrap_err()).is_none(),
                    "{case}"
                );
                (&[GET, DELETE], 1)
            }
        };
        assert_eq!(handoffs.load(Ordering::SeqCst), handoff_count, "{case}");
        assert_eq!(*http.seen_paths.lock().unwrap(), paths, "{case}");
        assert_eq!(
            http.responses.lock().unwrap().len(),
            2 - paths.len(),
            "{case}"
        );
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), paths.len(), "{case}");
        for (packet, cgi) in packets.iter().zip([402, 403]) {
            let wire = crate::business::split(packet).unwrap();
            assert_eq!(wire.cgi, cgi);
            let plain =
                crate::crypto::envelope_open(&wire.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&plain).unwrap();
            assert_eq!(p::scalar(&fields, 2).unwrap(), 2);
            assert_eq!(p::data(&fields, 3).unwrap(), [42, 0xac, 2]);
        }
    }
}

#[tokio::test]
async fn favorites_partial_batch_delete_observes_accepted_ids_in_distinct_sync_pages() {
    const REVIEWED: [(u32, u32); 3] = [(42, 7), (77, 8), (300, 9)];
    const GET: &str = "/cgi-bin/micromsg-bin/batchgetfavitem";
    const DELETE: &str = "/cgi-bin/micromsg-bin/batchdelfavitem";
    const SYNC: &str = "/cgi-bin/micromsg-bin/favsync";
    let state = client().export_account_state().unwrap();
    let base = p::bytes(1, &p::int32(1, 0));
    let detail = |(id, sequence): (u32, u32)| {
        let item = p::message(&[
            p::uint(1, id.into()),
            p::uint(2, 0),
            p::uint(4, 0),
            p::uint(6, sequence.into()),
        ])
        .unwrap();
        p::bytes(3, &item)
    };
    let snapshot = p::message(&[
        base.clone(),
        p::uint(2, 3),
        detail(REVIEWED[2]),
        detail(REVIEWED[0]),
        detail(REVIEWED[1]),
    ])
    .unwrap();
    let result = |id, ret| {
        let item = p::message(&[p::int32(1, ret), p::uint(2, id)]).unwrap();
        p::bytes(3, &item)
    };
    let acknowledgement = p::message(&[
        base,
        p::uint(2, 3),
        result(300, 0),
        result(77, -435),
        result(42, 0),
    ])
    .unwrap();
    let page = |id, sequence, cursor, more: bool| {
        let meta = p::message(&[
            p::uint(1, id),
            p::uint(2, 1),
            p::uint(3, 1),
            p::uint(4, 51),
            p::uint(5, sequence),
        ])
        .unwrap();
        let cmd = p::message(&[p::uint(1, 200), p::bytes(2, &p::buffer(&meta))]).unwrap();
        let changes = p::message(&[p::uint(1, 1), p::bytes(2, &cmd)]).unwrap();
        p::message(&[
            p::uint(1, 0),
            p::bytes(2, &changes),
            p::bytes(3, &p::buffer(&[cursor])),
            p::uint(4, more.into()),
        ])
        .unwrap()
    };
    let responses = [
        (402, snapshot),
        (403, acknowledgement),
        (400, page(42, 8, 2, true)),
        (400, page(300, 11, 3, false)),
    ]
    .map(|(cgi, raw)| Ok(synthetic_business_reply(&state, cgi, b"", &raw)));
    let (client, http, _, _) = scoped_fixture(responses.into(), false);

    let receipts = client
        .favorite_delete_batch_guarded(REVIEWED.to_vec(), || Ok(()), || Ok(()))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(receipts, [(42, true), (77, false), (300, true)]);
    assert_eq!(http.seen_paths.lock().unwrap().as_slice(), [GET, DELETE]);
    let mut cursor = vec![1];
    let mut confirmed = Vec::new();
    for (id, sequence, next) in [(42, 8, 2), (300, 11, 3)] {
        let result = client
            .favorites_delta_guarded(cursor, || Ok(()))
            .await
            .unwrap();
        assert_eq!(result.next_key, [next]);
        assert_eq!(result.more, next == 2);
        let [change] = result.changes.as_slice() else {
            panic!("Expected one target in this signed page");
        };
        assert_eq!(
            (change.id, change.sequence, change.deleted),
            (id, sequence, true)
        );
        assert!(receipts.contains(&(id, true)));
        assert!(REVIEWED
            .iter()
            .any(|&(reviewed_id, prior)| id == reviewed_id && sequence > prior));
        confirmed.push(change.id);
        cursor = result.next_key;
    }
    assert_eq!(confirmed, [42, 300]);
    assert!(http.responses.lock().unwrap().is_empty());
    assert_eq!(
        http.seen_paths.lock().unwrap().as_slice(),
        [GET, DELETE, SYNC, SYNC]
    );

    let packets = http.seen_packets.lock().unwrap();
    assert_eq!(packets.len(), 4);
    let packed_ids: Vec<u8> = REVIEWED
        .iter()
        .flat_map(|&(id, _)| p::varint(id.into()))
        .collect();
    for (index, packet) in packets.iter().enumerate() {
        let request = crate::business::split(packet).unwrap();
        assert_eq!(request.cgi, [402, 403, 400, 400][index]);
        let raw = crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
        let fields = p::decode(&raw).unwrap();
        if index < 2 {
            assert_eq!(p::scalar(&fields, 2).unwrap(), 3);
            assert_eq!(p::data(&fields, 3).unwrap(), packed_ids);
        } else {
            assert_eq!(p::scalar(&fields, 1).unwrap(), 1);
            assert_eq!(
                p::unbuffer(p::data(&fields, 3).unwrap()).unwrap(),
                [(index - 1) as u8]
            );
        }
    }
}

#[tokio::test]
async fn favorites_batch_delete_rejects_unbounded_or_noncanonical_targets_before_read() {
    let (client, http, _, _) = scoped_fixture(vec![], false);
    for selection in [
        vec![],
        vec![(42, 7)],
        vec![(0, 7), (42, 8)],
        vec![(42, 0), (300, 9)],
        vec![(42, 7), (42, 8)],
        vec![(300, 9), (42, 7)],
        (1..=11).map(|id| (id, 1)).collect(),
    ] {
        assert!(client
            .favorite_delete_batch_guarded(
                selection,
                || panic!("invalid selection reached handoff"),
                || panic!("invalid selection reached network guard"),
            )
            .await
            .is_err());
    }
    assert!(http.seen_packets.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_batch_tags_preserves_order_and_stops_at_uncertain_item() {
    use crate::favorites::FavoriteTagBatchStatus::*;
    use std::sync::atomic::AtomicUsize;

    let state = client().export_account_state().unwrap();
    let original = "<taglist><tag>original</tag><tag>shared</tag></taglist>";
    let already = "<taglist><tag>new&amp;&lt;</tag><tag>shared</tag></taglist>";
    let full = "<taglist><tag>original</tag><tag>shared</tag><tag>new&amp;&lt;</tag></taglist>";
    let fresh = "<taglist><tag>shared</tag><tag>new&amp;&lt;</tag></taglist>";
    let reordered =
        "<taglist><tag>shared</tag><tag>original</tag><tag>new&amp;&lt;</tag></taglist>";
    let capacity = format!(
        "<taglist>{}</taglist>",
        (0..12)
            .map(|i| format!("<tag>existing{i}</tag>"))
            .collect::<String>(),
    );
    let read = |items: &[(u32, u32, &str)]| {
        let mut fields = vec![p::bytes(1, &[8, 0]), p::uint(2, items.len() as u64)];
        fields.extend(items.iter().map(|&(id, seq, tags)| {
            let xml = format!("<favitem type=\"1\">{tags}</favitem>");
            let item = p::message(&[
                p::uint(1, u64::from(id)),
                p::uint(2, 0),
                p::bytes(3, xml.as_bytes()),
                p::uint(6, u64::from(seq)),
            ])
            .unwrap();
            p::bytes(3, &item)
        }));
        p::message(&fields).unwrap()
    };
    let ack = p::bytes(1, &[8, 0]);
    let reject = p::bytes(1, &p::int32(1, -435));
    for case in [
        "confirmed",
        "rejected_then_confirmed",
        "all_unchanged",
        "stale",
        "cap",
        "unsupported",
        "fresh_bytes_changed",
        "fresh_sequence_changed",
        "readback_reordered",
        "readback_same_sequence",
        "readback_wrong_id",
        "malformed_write_ack",
        "revoked_after_ack",
        "cancelled_at_handoff",
    ] {
        let original_42 = if case == "all_unchanged" {
            full
        } else {
            original
        };
        let original_300 = match case {
            "all_unchanged" => fresh,
            "cap" => &capacity,
            "unsupported" => "<tagidlist><tagid>7</tagid></tagidlist>",
            _ => "",
        };
        let initial = read(&[
            (300, if case == "stale" { 10 } else { 9 }, original_300),
            (42, 7, original_42),
            (77, 8, already),
        ]);
        let mut steps: Vec<(u64, Vec<u32>, Vec<u8>)> = vec![(402, vec![42, 77, 300], initial)];
        if !matches!(
            case,
            "all_unchanged" | "stale" | "cap" | "unsupported" | "cancelled_at_handoff"
        ) {
            let write_reply = match case {
                "rejected_then_confirmed" => reject.clone(),
                "malformed_write_ack" => vec![0],
                _ => ack.clone(),
            };
            steps.push((426, vec![42], write_reply));
            if !matches!(
                case,
                "rejected_then_confirmed" | "malformed_write_ack" | "revoked_after_ack"
            ) {
                let id = if case == "readback_wrong_id" { 77 } else { 42 };
                let seq = if case == "readback_same_sequence" {
                    7
                } else {
                    8
                };
                let returned = if case == "readback_reordered" {
                    reordered
                } else {
                    full
                };
                steps.push((402, vec![42], read(&[(id, seq, returned)])));
            }
            if matches!(
                case,
                "confirmed"
                    | "rejected_then_confirmed"
                    | "fresh_bytes_changed"
                    | "fresh_sequence_changed"
            ) {
                let seq = if case == "fresh_sequence_changed" {
                    10
                } else {
                    9
                };
                let returned = if case == "fresh_bytes_changed" {
                    "<unrelated/>"
                } else {
                    ""
                };
                steps.push((402, vec![300], read(&[(300, seq, returned)])));
                if matches!(case, "confirmed" | "rejected_then_confirmed") {
                    steps.push((426, vec![300], ack.clone()));
                    steps.push((402, vec![300], read(&[(300, 10, fresh)])));
                }
            }
        }
        let mut replies: Vec<_> = steps
            .iter()
            .map(|(cgi, _, raw)| Ok(synthetic_business_reply(&state, *cgi, b"", raw)))
            .collect();
        // Fail the assertion if the workflow makes an unplanned extra call.
        replies.push(Ok(synthetic_business_reply(&state, 426, b"", &ack)));
        let (client, http, _, _) = scoped_fixture(replies, false);
        let scoped_http = http.clone();
        let handoffs = Arc::new(AtomicUsize::new(0));
        let count = handoffs.clone();
        let result = client
            .favorite_add_tags_batch_guarded(
                vec![(42, 7), (77, 8), (300, 9)],
                vec!["shared".into(), "new&<".into(), "new&<".into()],
                move || {
                    count.fetch_add(1, Ordering::SeqCst);
                    anyhow::ensure!(case != "cancelled_at_handoff", "review ended");
                    Ok(())
                },
                move || {
                    anyhow::ensure!(
                        case != "revoked_after_ack"
                            || scoped_http.seen_paths.lock().unwrap().len() < 2,
                        "review ended"
                    );
                    Ok(())
                },
            )
            .await
            .unwrap();
        let expected = match case {
            "confirmed" => Some([Confirmed, Unchanged, Confirmed]),
            "rejected_then_confirmed" => Some([Rejected, Unchanged, Confirmed]),
            "all_unchanged" => Some([Unchanged, Unchanged, Unchanged]),
            "stale" | "cap" | "unsupported" => None,
            "fresh_bytes_changed" | "fresh_sequence_changed" => {
                Some([Confirmed, Unchanged, NotSubmitted])
            }
            "cancelled_at_handoff" => Some([NotSubmitted, NotSubmitted, NotSubmitted]),
            _ => Some([NeedsReview, NotSubmitted, NotSubmitted]),
        };
        assert_eq!(
            result,
            expected.map(|statuses| [42u32, 77, 300]
                .into_iter()
                .zip(statuses)
                .collect::<Vec<_>>()),
            "{case}"
        );
        assert_eq!(
            handoffs.load(Ordering::SeqCst),
            steps.iter().filter(|step| step.0 == 426).count()
                + usize::from(case == "cancelled_at_handoff"),
            "{case}"
        );
        assert_eq!(http.responses.lock().unwrap().len(), 1, "{case}");
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), steps.len(), "{case}");
        for (packet, (cgi, ids, _)) in packets.iter().zip(steps) {
            let request = crate::business::split(packet).unwrap();
            assert_eq!(request.cgi, cgi, "{case}");
            let raw =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&raw).unwrap();
            if cgi == 402 {
                let packed = ids
                    .iter()
                    .flat_map(|&id| p::varint(u64::from(id)))
                    .collect::<Vec<_>>();
                assert_eq!(p::scalar(&fields, 2).unwrap(), ids.len() as u64);
                assert_eq!(p::data(&fields, 3).unwrap(), packed);
            } else {
                assert_eq!(p::scalar(&fields, 2).unwrap(), u64::from(ids[0]));
                assert_eq!(p::data(&fields, 4).unwrap(), [8, 4, 16, 0]);
                let tag_update = p::decode(p::data(&fields, 6).unwrap()).unwrap();
                assert_eq!(p::data(&tag_update, 1).unwrap(), b"favitem.taglist");
                let expected = if ids[0] == 42 {
                    "<tag>original</tag><tag>shared</tag><tag>new&amp;&lt;</tag>"
                } else {
                    "<tag>shared</tag><tag>new&amp;&lt;</tag>"
                };
                assert_eq!(
                    p::data(&tag_update, 3).unwrap(),
                    expected.as_bytes(),
                    "{case}"
                );
            }
        }
    }
}

#[test]
fn favorites_batch_tags_preflight_only_admits_exact_resolved_direct_tags() {
    use crate::favorites::{additive_tags, exact_batch_tags, valid_batch_tag_additions};
    let parse =
        |inner: &str| exact_batch_tags(format!("<favitem type='1'>{inner}</favitem>").as_bytes());
    assert_eq!(parse(""), Some(vec![]));
    assert_eq!(parse("<taglist> \n\t</taglist><tagidlist/>"), Some(vec![]));
    let exact = ["a&b".to_owned(), "é".to_owned(), "e\u{301}".to_owned()];
    assert_eq!(
        parse("<taglist><tag>a&amp;b</tag><tag>é</tag><tag>e&#769;</tag></taglist>"),
        Some(exact.to_vec())
    );
    assert_eq!(
        additive_tags(exact.to_vec(), &["é".into(), "é".into(), "E".into()]),
        Some(["a&b", "é", "e\u{301}", "E"].map(str::to_owned).to_vec())
    );
    for rejected in [
        "<tagidlist><id>1</id></tagidlist>",
        "<taglist><tag>a</tag></taglist><tagidlist>7</tagidlist>",
        "<taglist/><taglist/>",
        "<wrapper><taglist/></wrapper>",
        "<taglist xmlns='urn:x'/>",
        "<taglist schema='new'/>",
        "<taglist><tag x='new'>a</tag></taglist>",
        "<taglist><tag xmlns='urn:x'>a</tag></taglist>",
        "<taglist><tag>a<!-- hidden -->b</tag></taglist>",
        "<taglist><tag>a&#133;b</tag></taglist>",
        "<taglist><tag>a&#8238;b</tag></taglist>",
        "<taglist><tag>a</tag><tag>a</tag></taglist>",
        "<taglist>junk<tag>a</tag></taglist>",
        "<taglist><unexpected/></taglist>",
        "<taglist><tag> </tag></taglist>",
        "<taglist><tag>comma,tag</tag></taglist>",
        "<tag>misplaced</tag>",
    ] {
        assert!(parse(rejected).is_none(), "{rejected}");
    }
    assert!(!valid_batch_tag_additions(&[]));
    assert!(!valid_batch_tag_additions(&["界".repeat(27)]));
    assert!(!valid_batch_tag_additions(&vec!["tag".to_owned(); 13]));
}

#[tokio::test]
async fn favorites_webpage_write_scopes_xml_and_route() {
    use crate::favorites::Write;
    let initial = client().export_account_state().unwrap();
    let response = [10, 2, 8, 0, 16, 44];
    let edit = [10, 2, 8, 0];
    let (client, http, _, _) = scoped_fixture(
        vec![
            Ok(synthetic_business_reply(&initial, 401, b"", &response)),
            Ok(synthetic_business_reply(&initial, 426, b"", &edit)),
        ],
        false,
    );
    let save = |address: &str| Write::SaveLink {
        title: "A & B".into(),
        address: address.into(),
        client_id: "123".into(),
        created: 1_700_000_000,
    };
    for invalid in [
        "javascript:alert(0)",
        "https:///example.test",
        "https://@example.test",
        "https://user:secret@example.test",
    ] {
        assert!(client
            .favorite_write_guarded(save(invalid), || Ok(()))
            .await
            .is_err());
    }
    assert_eq!(
        client
            .favorite_write_guarded(save("https://example.test/?a=1&b=2"), || Ok(()))
            .await
            .unwrap(),
        44
    );
    let revised = r#"<favitem type="5" version="2"><title>Revised</title></favitem>"#;
    assert_eq!(
        client
            .favorite_write_guarded(
                Write::EditLink {
                    id: 44,
                    revised_xml: revised.into()
                },
                || Ok(())
            )
            .await
            .unwrap(),
        44
    );
    assert_eq!(
        *http.seen_paths.lock().unwrap(),
        [
            "/cgi-bin/micromsg-bin/addfavitem",
            "/cgi-bin/micromsg-bin/modfavitem"
        ]
    );
    let packets = http.seen_packets.lock().unwrap();
    let body = |index: usize, cgi| {
        let envelope = crate::business::split(&packets[index]).unwrap();
        assert_eq!(envelope.cgi, cgi);
        p::decode(
            &crate::crypto::envelope_open(&envelope.payload, &initial.request_key, b"").unwrap(),
        )
        .unwrap()
    };
    let saved = body(0, 401);
    assert_eq!(p::scalar(&saved, 3).unwrap(), 5);
    assert_eq!(p::scalar(&saved, 4).unwrap(), 6);
    assert_eq!(p::data(&saved, 5).unwrap(), b"123");
    let xml = std::str::from_utf8(p::data(&saved, 6).unwrap()).unwrap();
    assert!(xml.contains("<title>A &amp; B</title>"));
    assert!(xml.contains(&format!("<fromusr>{}</fromusr>", initial.own_username)));
    assert!(xml.contains("<link>https://example.test/?a=1&amp;b=2</link>"));
    assert!(xml.contains("<weburlitem><pagetitle>A &amp; B</pagetitle><clean_url>https://example.test/?a=1&amp;b=2</clean_url></weburlitem>"));
    let edited = body(1, 426);
    assert_eq!(p::scalar(&edited, 2).unwrap(), 44);
    assert_eq!(p::data(&edited, 4).unwrap(), [8, 1, 16, 0]);
    assert_eq!(p::data(&edited, 7).unwrap(), revised.as_bytes());
}

#[tokio::test]
async fn favorites_save_rejection_is_not_success_or_resubmitted() {
    use crate::{favorites::Write, Service, ServiceRejected};
    let initial = client().export_account_state().unwrap();
    let rejected =
        p::message(&[p::bytes(1, &p::uint(1, (-1_i64) as u64)), p::uint(2, 44)]).unwrap();
    let (client, http, _, _) = scoped_fixture(
        vec![Ok(synthetic_business_reply(&initial, 401, b"", &rejected))],
        false,
    );
    let err = client
        .favorite_write_guarded(
            Write::SaveText {
                client_id: "123".into(),
                text: "test".into(),
                created: 1_700_000_000,
            },
            || Ok(()),
        )
        .await
        .unwrap_err();
    assert_eq!(
        ServiceRejected::find(&err).map(|value| (value.service, value.code)),
        Some((Service::Favorites, -1))
    );
    assert_eq!(
        *http.seen_paths.lock().unwrap(),
        ["/cgi-bin/micromsg-bin/addfavitem"]
    );
}

#[tokio::test]
async fn favorites_write_rejects_empty_scope_without_network() {
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorite_write_guarded(
            crate::favorites::Write::Delete { id: 42 },
            || anyhow::bail!("scope ended")
        )
        .await
        .is_err());
    assert!(http.seen_paths.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_inline_registration_adds_once_and_reconciles_only_exact_owned_copy() {
    use crate::favorites::{NoteRegistration, Write};
    const ID: u32 = 42;
    const SOURCE: &str = "41700000000";
    const CREATED: u32 = 1_700_000_000;
    const TEXT: &str = "copy <text> & 图\nsecond line";
    const TITLE: &str = "Reviewed <title> & 图";
    const ADDRESS: &str = "https://example.test/read?a=1&b=2";
    const XML_ADDRESS: &str = "https://example.test/read?a=1&amp;b=2";
    const ADD: &str = "/cgi-bin/micromsg-bin/addfavitem";
    const GET: &str = "/cgi-bin/micromsg-bin/batchgetfavitem";

    fn child<'a, 'input: 'a>(
        node: roxmltree::Node<'a, 'input>,
        tag: &str,
    ) -> roxmltree::Node<'a, 'input> {
        node.children().find(|n| n.has_tag_name(tag)).unwrap()
    }

    let state = client().export_account_state().unwrap();
    let owner = &state.own_username;
    let text_xml = format!(
        r#"<favitem type="1" version="2"><desc>copy &lt;text&gt; &amp; 图
second line</desc><source sourcetype="6"><sourceid>{SOURCE}</sourceid><fromusr>{owner}</fromusr><tousr>{owner}</tousr><createtime>{CREATED}</createtime></source><extra/></favitem>"#,
    );
    let link_xml = format!(
        r#"<favitem type="5"><title>Reviewed &lt;title&gt; &amp; 图</title><source sourcetype="6"><sourceid>{SOURCE}</sourceid><fromusr>{owner}</fromusr><tousr>{owner}</tousr><link>{XML_ADDRESS}</link><createtime>{CREATED}</createtime></source><weburlitem><pagetitle>Reviewed &lt;title&gt; &amp; 图</pagetitle><clean_url>{XML_ADDRESS}</clean_url></weburlitem></favitem>"#,
    );
    for case in [
        "text",
        "text_source_attr",
        "link",
        "text_different",
        "text_duplicate",
        "kind_changed",
        "from_changed",
        "to_changed",
        "source_changed",
        "source_attr_changed",
        "source_attr_and_child",
        "source_type_changed",
        "source_duplicate",
        "time_changed",
        "link_wrong_title",
        "link_wrong_page_title",
        "link_wrong_source_url",
        "link_wrong_clean_url",
        "link_duplicate_clean_url",
        "wrong_id",
        "no_sequence",
        "deleted",
        "rejected",
        "revoked_after_add",
        "revoked_before_add",
        "unsupported",
    ] {
        let is_link = case.starts_with("link");
        let operation = if is_link {
            Write::SaveLink {
                client_id: SOURCE.into(),
                created: CREATED,
                title: TITLE.into(),
                address: ADDRESS.into(),
            }
        } else if case == "unsupported" {
            Write::Delete { id: ID }
        } else {
            Write::SaveText {
                client_id: SOURCE.into(),
                created: CREATED,
                text: TEXT.into(),
            }
        };
        let content = match case {
            "text_different" => text_xml.replace("second line", "changed line"),
            "text_duplicate" => text_xml.replace("</desc>", "</desc><desc>another</desc>"),
            "kind_changed" => text_xml.replace("type=\"1\"", "type=\"2\""),
            "from_changed" => text_xml.replace(
                &format!("<fromusr>{owner}</fromusr>"),
                "<fromusr>different_owner</fromusr>",
            ),
            "to_changed" => text_xml.replace(
                &format!("<tousr>{owner}</tousr>"),
                "<tousr>different_owner</tousr>",
            ),
            "source_changed" => text_xml.replace(SOURCE, "41700000001"),
            "text_source_attr" | "source_attr_changed" | "source_attr_and_child" => {
                let id = if case == "source_attr_changed" {
                    "41700000001"
                } else {
                    SOURCE
                };
                let xml = text_xml.replace(
                    "<source sourcetype=\"6\">",
                    &format!("<source sourcetype=\"6\" sourceid=\"{id}\">"),
                );
                if case == "source_attr_and_child" {
                    xml
                } else {
                    xml.replace(&format!("<sourceid>{SOURCE}</sourceid>"), "")
                }
            }
            "source_type_changed" => text_xml.replace("sourcetype=\"6\"", "sourcetype=\"1\""),
            "source_duplicate" => {
                text_xml.replace("</source>", "</source><source sourcetype=\"6\"/>")
            }
            "time_changed" => text_xml.replace("1700000000", "1700000001"),
            "link_wrong_title" => link_xml.replace(
                "<title>Reviewed &lt;title&gt; &amp; 图</title>",
                "<title>unexpected</title>",
            ),
            "link_wrong_page_title" => link_xml.replace(
                "<pagetitle>Reviewed &lt;title&gt; &amp; 图</pagetitle>",
                "<pagetitle>unexpected</pagetitle>",
            ),
            "link_wrong_source_url" => link_xml.replace(
                &format!("<link>{XML_ADDRESS}</link>"),
                "<link>https://other.test/</link>",
            ),
            "link_wrong_clean_url" => link_xml.replace(
                &format!("<clean_url>{XML_ADDRESS}</clean_url>"),
                "<clean_url>https://other.test/</clean_url>",
            ),
            "link_duplicate_clean_url" => link_xml.replace(
                "</clean_url>",
                "</clean_url><clean_url>https://other.test/</clean_url>",
            ),
            _ if is_link => link_xml.clone(),
            _ => text_xml.clone(),
        };
        let ack = if case == "rejected" {
            p::bytes(1, &p::int32(1, -435))
        } else {
            p::message(&[p::bytes(1, &[8, 0]), p::uint(2, ID.into())]).unwrap()
        };
        let item = p::message(&[
            p::uint(1, u64::from(ID) + u64::from(case == "wrong_id")),
            p::uint(2, 0),
            p::bytes(3, content.as_bytes()),
            p::uint(4, u64::from(case == "deleted")),
            p::uint(6, if case == "no_sequence" { 0 } else { 2 }),
        ])
        .unwrap();
        let readback =
            p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &item)]).unwrap();
        // Queue both responses even when they should be unused so unexpected
        // calls are observable in the transport's captured paths.
        let recover_later = matches!(case, "text_different" | "link_wrong_clean_url");
        let mut replies = vec![
            Ok(synthetic_business_reply(&state, 401, b"", &ack)),
            Ok(synthetic_business_reply(&state, 402, b"", &readback)),
        ];
        if recover_later {
            let exact = if is_link { &link_xml } else { &text_xml };
            let item = p::message(&[
                p::uint(1, ID.into()),
                p::uint(2, 0),
                p::bytes(3, exact.as_bytes()),
                p::uint(6, 2),
            ]).unwrap();
            let readback =
                p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &item)]).unwrap();
            replies.push(Ok(synthetic_business_reply(&state, 402, b"", &readback)));
        }
        let (client, http, _, _) = scoped_fixture(replies, false);
        let operation = Arc::new(operation);
        let active = Arc::new(AtomicBool::new(true));
        let submit_active = active.clone();
        let result = client
            .favorite_register_inline_guarded(
                operation.clone(),
                move || {
                    anyhow::ensure!(case != "revoked_before_add", "review ended");
                    if case == "revoked_after_add" {
                        submit_active.store(false, Ordering::Release);
                    }
                    Ok(())
                },
                move || {
                    anyhow::ensure!(active.load(Ordering::Acquire), "review ended");
                    Ok(())
                },
            )
            .await;
        let expected_paths: &[&str] = match case {
            "rejected" => {
                assert_eq!(
                    result
                        .unwrap_err()
                        .downcast_ref::<crate::ServiceRejected>()
                        .unwrap()
                        .code,
                    -435
                );
                &[ADD]
            }
            "revoked_before_add" | "unsupported" => {
                assert!(result.is_err(), "{case}");
                &[]
            }
            "revoked_after_add" => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::AwaitingReadback { id: ID }
                );
                &[ADD]
            }
            "text" | "text_source_attr" | "link" => {
                assert_eq!(result.unwrap(), NoteRegistration::Confirmed { id: ID });
                &[ADD, GET]
            }
            _ => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::AwaitingReadback { id: ID },
                    "{case}"
                );
                if recover_later {
                    let recovered = client.favorites_details_guarded(vec![ID], || Ok(())).await.unwrap();
                    assert!(matches!(recovered.as_slice(), [detail] if
                        operation.matches_inline_readback(detail, ID, owner)));
                    &[ADD, GET, GET]
                } else {
                    &[ADD, GET]
                }
            }
        };
        assert_eq!(*http.seen_paths.lock().unwrap(), expected_paths, "{case}");
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), expected_paths.len(), "{case}");
        for (packet, cgi) in packets.iter().zip([401, 402, 402]) {
            let request = crate::business::split(packet).unwrap();
            assert_eq!(request.cgi, cgi);
            let raw =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&raw).unwrap();
            if cgi == 401 {
                assert_eq!(p::data(&fields, 2).unwrap(), SOURCE.as_bytes());
                assert_eq!(p::scalar(&fields, 3).unwrap(), if is_link { 5 } else { 1 });
                assert_eq!(p::scalar(&fields, 4).unwrap(), 6);
                assert_eq!(p::data(&fields, 5).unwrap(), SOURCE.as_bytes());
                let xml = std::str::from_utf8(p::data(&fields, 6).unwrap()).unwrap();
                let document = roxmltree::Document::parse(xml).unwrap();
                let root = document.root_element();
                let source = child(root, "source");
                assert_eq!(source.attribute("sourcetype"), Some("6"));
                assert_eq!(child(source, "sourceid").text(), Some(SOURCE));
                assert_eq!(child(source, "fromusr").text(), Some(owner.as_str()));
                assert_eq!(child(source, "tousr").text(), Some(owner.as_str()));
                assert_eq!(child(source, "createtime").text(), Some("1700000000"));
                if is_link {
                    let web = child(root, "weburlitem");
                    assert_eq!(child(root, "title").text(), Some(TITLE));
                    assert_eq!(child(source, "link").text(), Some(ADDRESS));
                    assert_eq!(child(web, "pagetitle").text(), Some(TITLE));
                    assert_eq!(child(web, "clean_url").text(), Some(ADDRESS));
                } else {
                    assert_eq!(child(root, "desc").text(), Some(TEXT));
                }
                assert_eq!(
                    source.children().filter(|n| n.is_element()).count(),
                    if is_link { 5 } else { 4 }
                );
            } else {
                assert_eq!(p::scalar(&fields, 2).unwrap(), 1);
                assert_eq!(p::data(&fields, 3).unwrap(), [ID as u8]);
            }
        }
    }
}

#[tokio::test]
async fn favorites_registration_retries_only_transient_readback_of_the_acknowledged_id() {
    use crate::favorites::{NoteRegistration, Write};
    use crate::transport::{
        HttpRequest, HttpResponse, HttpTransport, TransportError, TransportFuture,
    };

    struct ReadbackHttp {
        signed: ScriptedShortHttp,
        fail_read: Option<TransportError>,
    }
    impl HttpTransport for ReadbackHttp {
        fn send<'a>(&'a self, request: HttpRequest) -> TransportFuture<'a, Result<HttpResponse>> {
            let reply = self.signed.send(request);
            // Decode and record the actual signed request before modeling
            // loss of its response. Never synthesize the ID from test intent.
            if self.signed.seen_paths.lock().unwrap().len() == 2 {
                if let Some(error) = self.fail_read {
                    return Box::pin(async move { Err(error.into()) });
                }
            }
            reply
        }
    }

    const ID: u32 = 301;
    const CID: &str = "41700000000";
    const ADD: &str = "/cgi-bin/micromsg-bin/addfavitem";
    const GET: &str = "/cgi-bin/micromsg-bin/batchgetfavitem";
    const CREATED: u32 = 1_700_000_000;
    let state = client().export_account_state().unwrap();
    let xml = format!(concat!(
        "<favitem type=\"1\"><desc>Reviewed original</desc><source sourcetype=\"6\" sourceid=\"{cid}\">",
        "<fromusr>{owner}</fromusr><tousr>{owner}</tousr><createtime>{created}</createtime>",
        "</source></favitem>"
    ), cid=CID, owner=state.own_username, created=CREATED);
    let brief = |fields: &[Vec<u8>]| p::message(fields).unwrap();
    let base = p::bytes(1, &p::int32(1, 0));
    let add = brief(&[base.clone(), p::uint(2, ID.into())]);
    let empty = brief(&[base.clone(), p::uint(2, 0)]);
    let item = |id, desc: &str, flags| {
        brief(&[
            p::uint(1, id),
            p::uint(2, 0),
            p::bytes(3, desc.as_bytes()),
            p::uint(4, flags),
            p::uint(6, 1),
        ])
    };
    let full = |id, desc: &str, flags| {
        brief(&[
            base.clone(),
            p::uint(2, 1),
            p::bytes(3, &item(id, desc, flags)),
        ])
    };
    let good = full(ID.into(), &xml, 0);
    let reject_base = p::bytes(1, &p::int32(1, -435));

    for (first_add, first_read, second_read, fail_read, revoke, attempts, confirmed) in [
        (&add, &empty, &good, None, false, 3, true),
        (
            &add,
            &good,
            &good,
            Some(TransportError::Timeout),
            false,
            3,
            true,
        ),
        (
            &add,
            &good,
            &good,
            Some(TransportError::Disconnected),
            false,
            2,
            false,
        ),
        (&add, &empty, &empty, None, false, 3, false),
        (&add, &empty, &good, None, true, 2, false),
        (
            &add,
            &full(u64::from(ID + 1), &xml, 0),
            &good,
            None,
            false,
            2,
            false,
        ),
        (
            &add,
            &full(ID.into(), &xml.replace("Reviewed original", "Different"), 0),
            &good,
            None,
            false,
            2,
            false,
        ),
        (
            &add,
            &full(ID.into(), &xml, 1),
            &good,
            None,
            false,
            2,
            false,
        ),
        (&add, &reject_base, &good, None, false, 2, false),
        (&add, &base, &good, None, false, 2, false), // no explicit count
        (
            &add,
            &brief(&[base.clone(), p::uint(2, 0), p::uint(4, 0)]),
            &good,
            None,
            false,
            2,
            false,
        ),
        (
            &add,
            &brief(&[
                base.clone(),
                p::uint(2, 0),
                p::bytes(3, &item(ID.into(), &xml, 0)),
            ]),
            &good,
            None,
            false,
            2,
            false,
        ),
        (&reject_base, &empty, &good, None, false, 1, false),
        (&base, &empty, &good, None, false, 1, false), // no positive ID
    ] {
        let short = synthetic_short_session();
        let http = Arc::new(ReadbackHttp {
            signed: ScriptedShortHttp {
                session: short.clone(),
                responses: Mutex::new(
                    [
                        Ok(synthetic_business_reply(&state, 401, b"", first_add)),
                        Ok(synthetic_business_reply(&state, 402, b"", first_read)),
                        Ok(synthetic_business_reply(&state, 402, b"", second_read)),
                        Ok(synthetic_business_reply(&state, 402, b"", &good)),
                    ]
                    .into(),
                ),
                seen_paths: Mutex::new(vec![]),
                seen_packets: Mutex::new(vec![]),
            },
            fail_read,
        });
        let runner = crate::transport::ProtocolTransport::new(
            Arc::new(UnusedStreamTransport),
            http.clone(),
            Arc::new(MockClock(AtomicU64::new(100))),
        );
        let account = NativeClient::from_account_with_transport(
            state.clone(),
            NativeOptions::default(),
            runner,
        )
        .unwrap();
        let signing = account.owned_account().unwrap().short_link.clone();
        signing.put_at_ms(&state.long_host, short, 100);
        let host = state.long_host.clone();
        let reads = http.clone();
        let result = account
            .favorite_register_inline_guarded(
                Write::SaveText {
                    client_id: CID.into(),
                    text: "Reviewed original".into(),
                    created: CREATED,
                },
                || Ok(()),
                move || {
                    let completed = reads.signed.seen_paths.lock().unwrap().len();
                    ensure!(!revoke || completed < 2, "review ended");
                    // The real failed exchange invalidates the cached short
                    // link before returning. Model renewal only in the fixture;
                    // production must obtain its next authenticated session.
                    if completed == 2
                        && fail_read == Some(TransportError::Timeout)
                        && signing.get_at_ms(&host, 100).is_none()
                    {
                        signing.put_at_ms(&host, synthetic_short_session(), 100);
                    }
                    Ok(())
                },
            )
            .await;
        if attempts == 1 {
            assert!(result.is_err());
        } else {
            assert_eq!(
                result.unwrap(),
                if confirmed {
                    NoteRegistration::Confirmed { id: ID }
                } else {
                    NoteRegistration::AwaitingReadback { id: ID }
                }
            );
        }
        let expected = [ADD, GET, GET];
        assert_eq!(
            http.signed.seen_paths.lock().unwrap().as_slice(),
            &expected[..attempts]
        );
        assert_eq!(http.signed.responses.lock().unwrap().len(), 4 - attempts);
        let packets = http.signed.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), attempts);
        for (packet, cgi) in packets.iter().zip([401, 402, 402]) {
            let request = crate::business::split(packet).unwrap();
            assert_eq!(request.cgi, cgi);
            if cgi == 402 {
                let raw = crate::crypto::envelope_open(&request.payload, &state.request_key, b"")
                    .unwrap();
                let fields = p::decode(&raw).unwrap();
                assert_eq!(p::scalar(&fields, 2).unwrap(), 1);
                assert_eq!(p::data(&fields, 3).unwrap(), p::varint(ID.into()));
            }
        }
    }
}

#[tokio::test]
async fn favorites_chat_media_registration_checks_native_source_and_both_receipts() {
    use crate::favorites::{
        FavoriteDirectChatMediaSource, MixedNoteMediaFormat, MixedNoteOriginalUpload,
        MixedNoteThumbnailUpload, NoteRegistration, UploadedFavoriteChatMedia,
    };
    const OWNER: &str = "wxid_verified_owner";
    const PEER: &str = "wxid_verified_peer";
    const MESSAGE: u64 = 4_321_234_567_890;
    const CREATED: u32 = 1_700_000_000;
    const CID: &str = "421700000000";
    const DATA: &str = "0123456789abcdef0123456789abcdef";
    const JPEG: &[u8] = b"\xff\xd8\xff\xe1fixture original\xff\xd9";
    const PNG: &[u8] = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDRfixture original";
    const MP4: &[u8] = b"\0\0\0\x10ftypisom\0\0\0\0";
    const THUMB: &[u8] = b"\xff\xd8\xff\xe0fixture thumbnail\xff\xd9";
    let mut state = client().export_account_state().unwrap();
    state.own_username = OWNER.into();
    let head_md5 = |bytes: &[u8]| {
        let mut padded = [0; 256];
        padded[..bytes.len()].copy_from_slice(bytes);
        hex::encode(crate::crypto::md5_array(&padded))
    };
    let fixture = |replies| {
        let short = synthetic_short_session();
        let http = Arc::new(ScriptedShortHttp {
            session: short.clone(),
            responses: Mutex::new(replies),
            seen_paths: Mutex::new(vec![]),
            seen_packets: Mutex::new(vec![]),
        });
        let transport = crate::transport::ProtocolTransport::new(
            Arc::new(UnusedStreamTransport),
            http.clone(),
            Arc::new(MockClock(AtomicU64::new(100))),
        );
        let client = NativeClient::from_account_with_transport_and_persistence(
            state.clone(),
            NativeOptions::default(),
            transport,
            Arc::new(RecordingPersistence {
                fail: AtomicBool::new(false),
                cookies: Mutex::new(vec![]),
            }),
        )
        .unwrap();
        client
            .owned_account()
            .unwrap()
            .short_link
            .put_at_ms("long.weixin.qq.com", short, 100);
        (client, http)
    };
    for case in [
        "inbound_jpeg",
        "inbound_png",
        "outbound_mp4",
        "wrong_source_type",
        "wrong_real",
        "wrong_message",
        "wrong_time",
        "wrong_data_source",
        "wrong_original",
        "wrong_thumb",
        "wrong_id",
        "zero_sequence",
        "rejected",
        "bad_ack",
        "before_scope_ends",
        "after_scope_ends",
    ] {
        let (outgoing, kind, format, ext, bytes) = match case {
            "outbound_mp4" => (true, 4u64, MixedNoteMediaFormat::Mp4, "mp4", MP4),
            "inbound_png" => (false, 2, MixedNoteMediaFormat::Png, "png", PNG),
            _ => (false, 2, MixedNoteMediaFormat::Jpeg, "jpg", JPEG),
        };
        let source =
            FavoriteDirectChatMediaSource::new(PEER.into(), outgoing, MESSAGE, CREATED).unwrap();
        assert!(source.matches_owner(OWNER));
        assert!(!source.matches_owner(PEER));
        assert!(!source.matches_owner("display alias"));
        let original_md5 = crate::crypto::md5_array(bytes);
        let thumb_md5 = crate::crypto::md5_array(THUMB);
        let asset = UploadedFavoriteChatMedia::bind(
            source,
            CID.into(),
            DATA.into(),
            MixedNoteOriginalUpload::from_completed_transfer(
                format,
                "resource.original".into(),
                [1; 16],
                original_md5,
                bytes.len() as u32,
                bytes,
            )
            .unwrap(),
            MixedNoteThumbnailUpload::from_completed_transfer(
                "resource.thumb".into(),
                [2; 16],
                thumb_md5,
                THUMB.len() as u32,
                THUMB,
            )
            .unwrap(),
        )
        .unwrap();
        let to = if outgoing { PEER } else { OWNER };
        let real = if outgoing { OWNER } else { PEER };
        let identity = format!("{to}#{MESSAGE}");
        let source = format!(
            "<source sourcetype=\"21\" sourceid=\"{identity}\"><fromusr>{PEER}</fromusr><tousr>{to}</tousr><realchatname>{real}</realchatname><msgid>{MESSAGE}</msgid><createtime>{CREATED}</createtime></source>"
        );
        let head = head_md5(bytes);
        let thumb_head = head_md5(THUMB);
        let original_md5 = hex::encode(original_md5);
        let thumb_md5 = hex::encode(thumb_md5);
        let media = format!(
            concat!(
                "<datalist><dataitem datatype=\"{kind}\" dataid=\"{data}\" datasourceid=\"{identity}\">",
                "<datafmt>{ext}</datafmt><thumbfullsize>{thumb_len}</thumbfullsize>",
                "<cdn_dataurl>resource.original</cdn_dataurl><cdn_datakey>{key}</cdn_datakey>",
                "<cdn_thumburl>resource.thumb</cdn_thumburl><cdn_thumbkey>{thumb_key}</cdn_thumbkey>",
                "<head256md5>{head}</head256md5><fullmd5>{full}</fullmd5>",
                "<thumbhead256md5>{thumb_head}</thumbhead256md5><thumbfullmd5>{thumb_full}</thumbfullmd5>",
                "<fullsize>{len}</fullsize></dataitem></datalist>"
            ),
            kind = kind, data = DATA, identity = identity, ext = ext, thumb_len = THUMB.len(),
            key = "01".repeat(16), thumb_key = "02".repeat(16), head = head,
            full = original_md5, thumb_head = thumb_head, thumb_full = thumb_md5, len = bytes.len(),
        );
        let encoded_xml = format!("<favitem type=\"{kind}\"><ctrlflag>0</ctrlflag><version>0</version>{source}{media}</favitem>");
        let xml = match case {
            "wrong_source_type" => encoded_xml.replace("sourcetype=\"21", "sourcetype=\"6"),
            "wrong_real" => encoded_xml.replace(
                &format!("<realchatname>{real}"),
                "<realchatname>wxid_replaced",
            ),
            "wrong_message" => encoded_xml.replace(&format!("<msgid>{MESSAGE}"), "<msgid>123"),
            "wrong_time" => encoded_xml.replace("<createtime>1700000000", "<createtime>1700000001"),
            "wrong_data_source" => encoded_xml.replace("datasourceid=\"", "ignoredsourceid=\""),
            "wrong_original" => encoded_xml.replace(">resource.original", ">different.original"),
            "wrong_thumb" => encoded_xml.replace(&thumb_md5, &"03".repeat(16)),
            _ => encoded_xml.clone(),
        };
        let add = match case {
            "rejected" => p::bytes(1, &p::int32(1, -435)),
            "bad_ack" => p::bytes(1, &[8, 0]),
            _ => p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 47)]).unwrap(),
        };
        let detail = p::message(&[
            p::uint(1, if case == "wrong_id" { 99 } else { 47 }),
            p::uint(2, 0),
            p::bytes(3, xml.as_bytes()),
            p::uint(6, if case == "zero_sequence" { 0 } else { 5 }),
        ])
        .unwrap();
        let get = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &detail)]).unwrap();
        let (client, http) = fixture(
            [
                Ok(synthetic_business_reply(&state, 401, b"", &add)),
                Ok(synthetic_business_reply(&state, 402, b"", &get)),
            ]
            .into(),
        );
        let active = Arc::new(AtomicBool::new(true));
        let pin = active.clone();
        let result = client
            .favorite_register_uploaded_chat_media_guarded(
                asset,
                move || {
                    anyhow::ensure!(case != "before_scope_ends", "review ended");
                    if case == "after_scope_ends" {
                        pin.store(false, Ordering::Release);
                    }
                    Ok(())
                },
                move || {
                    anyhow::ensure!(active.load(Ordering::Acquire), "review ended");
                    Ok(())
                },
            )
            .await;
        let expected = match case {
            "before_scope_ends" => {
                assert!(result.is_err());
                0
            }
            "rejected" => {
                assert_eq!(
                    crate::ServiceRejected::find(&result.unwrap_err())
                        .unwrap()
                        .code,
                    -435
                );
                1
            }
            "bad_ack" => {
                assert!(result.is_err());
                1
            }
            "after_scope_ends" => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::AwaitingReadback { id: 47 }
                );
                1
            }
            "inbound_jpeg" | "inbound_png" | "outbound_mp4" => {
                assert_eq!(result.unwrap(), NoteRegistration::Confirmed { id: 47 });
                2
            }
            _ => {
                assert_eq!(
                    result.unwrap(),
                    NoteRegistration::AwaitingReadback { id: 47 },
                    "{case}"
                );
                2
            }
        };
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), expected, "{case}");
        assert_eq!(http.responses.lock().unwrap().len(), 2 - expected, "{case}");
        for (packet, cgi) in packets.iter().zip([401, 402]) {
            let envelope = crate::business::split(packet).unwrap();
            assert_eq!(envelope.cgi, cgi);
            let plain =
                crate::crypto::envelope_open(&envelope.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&plain).unwrap();
            if cgi == 401 {
                assert_eq!(fields.len(), 6);
                assert_eq!(p::data(&fields, 2).unwrap(), CID.as_bytes());
                assert_eq!(p::scalar(&fields, 3).unwrap(), kind);
                assert_eq!(p::scalar(&fields, 4).unwrap(), 21);
                assert_eq!(p::data(&fields, 5).unwrap(), identity.as_bytes());
                assert_eq!(p::data(&fields, 6).unwrap(), encoded_xml.as_bytes());
            } else {
                assert_eq!(p::scalar(&fields, 2).unwrap(), 1);
                assert_eq!(p::data(&fields, 3).unwrap(), [47]);
            }
        }
    }
    for bad in [
        "alias",
        "wxid_",
        "wxid_room@chatroom",
        "wxid_bad#delimiter",
        "filehelper",
        "gh_official",
    ] {
        assert!(FavoriteDirectChatMediaSource::new(bad.into(), false, MESSAGE, CREATED).is_err());
    }
}

#[tokio::test]
async fn favorites_note_registration_adds_once_then_reads_only_acknowledged_id() {
    use crate::favorites::{
        NoteDocumentUpload, NoteRegistration, TextNoteDocument, UploadedTextNote,
    };
    let starting = client().export_account_state().unwrap();
    let source = "11111111111111111111111111111111";
    let body = "22222222222222222222222222222222";
    let summary = "33333333333333333333333333333333";
    let doc = TextNoteDocument::new("title", &["text".into()]).unwrap();
    let size = doc.html().len() as u32;
    let md5 = crate::crypto::md5_array(doc.html());
    let note = || {
        UploadedTextNote::bind(
            &doc,
            NoteDocumentUpload::from_completed_transfer(
                "trusted.locator".into(),
                [1; 16],
                md5,
                size,
            )
            .unwrap(),
            "41700000000".into(),
            source.into(),
            body.into(),
            summary.into(),
            1_700_000_000,
        )
        .unwrap()
    };
    for matching in [true, false] {
        let locator = if matching {
            "trusted.locator"
        } else {
            "another.locator"
        };
        let content = format!(
            r#"<favitem type="18"><source sourcetype="6" sourceid="{source}"><fromusr>{}</fromusr></source><datalist><dataitem datatype="8" dataid="{body}" htmlid="WeNoteHtmlFile"><datafmt>.htm</datafmt><cdn_dataurl>{locator}</cdn_dataurl><cdn_datakey>01010101010101010101010101010101</cdn_datakey><fullmd5>{}</fullmd5><fullsize>{size}</fullsize></dataitem></datalist></favitem>"#,
            starting.own_username,
            hex::encode(md5)
        );
        let add_ack = [10, 2, 8, 0, 16, 42];
        let item = p::message(&[
            p::uint(1, 42),
            p::uint(2, 0),
            p::bytes(3, content.as_bytes()),
            p::uint(6, 1),
        ])
        .unwrap();
        let reply = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &item)]).unwrap();
        let (client, http, _, _) = scoped_fixture(
            vec![
                Ok(synthetic_business_reply(&starting, 401, b"", &add_ack)),
                Ok(synthetic_business_reply(&starting, 402, b"", &reply)),
            ],
            false,
        );
        let result = client
            .favorite_register_uploaded_text_note_guarded(note(), || Ok(()))
            .await
            .unwrap();
        assert_eq!(
            result,
            if matching {
                NoteRegistration::Confirmed { id: 42 }
            } else {
                NoteRegistration::AwaitingReadback { id: 42 }
            }
        );
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            [
                "/cgi-bin/micromsg-bin/addfavitem",
                "/cgi-bin/micromsg-bin/batchgetfavitem"
            ]
        );
        let packets = http.seen_packets.lock().unwrap();
        let request = crate::business::split(&packets[1]).unwrap();
        let bytes =
            crate::crypto::envelope_open(&request.payload, &starting.request_key, b"").unwrap();
        assert_eq!(p::data(&p::decode(&bytes).unwrap(), 3).unwrap(), [42]);
    }
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorite_register_uploaded_text_note_guarded(note(), || anyhow::bail!("revoked"))
        .await
        .is_err());
    assert!(http.seen_packets.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_mixed_registration_never_repeats_add_and_requires_both_media_receipts_in_readback(
) {
    use crate::favorites::{
        MixedNoteBlock, MixedNoteDocument, MixedNoteMediaFormat, MixedNoteOriginalUpload,
        MixedNoteThumbnailUpload, NoteDocumentUpload, NoteRegistration, UploadedMixedNote,
        UploadedMixedNoteAttachment,
    };
    let state = client().export_account_state().unwrap();
    let doc = MixedNoteDocument::new(
        "Mixed fixture",
        &[
            MixedNoteBlock::Text("before".into()),
            MixedNoteBlock::Image,
            MixedNoteBlock::Text("after".into()),
        ],
    )
    .unwrap();
    let original = b"\xff\xd8\xff\xe0opaque fixture\xff\xd9";
    let thumb = b"\xff\xd8\xff\xe0other fixture\xff\xd9";
    let note = || {
        let attachment = UploadedMixedNoteAttachment::bind(
            &doc.media()[0],
            "4".repeat(32),
            MixedNoteOriginalUpload::from_completed_transfer(
                MixedNoteMediaFormat::Jpeg,
                "original.id".into(),
                [3; 16],
                crate::crypto::md5_array(original),
                original.len() as u32,
                original,
            )
            .unwrap(),
            MixedNoteThumbnailUpload::from_completed_transfer(
                "thumb.id".into(),
                [4; 16],
                crate::crypto::md5_array(thumb),
                thumb.len() as u32,
                thumb,
            )
            .unwrap(),
        )
        .unwrap();
        UploadedMixedNote::bind(
            &doc,
            NoteDocumentUpload::from_completed_transfer(
                "html.id".into(),
                [2; 16],
                crate::crypto::md5_array(doc.html()),
                doc.html().len() as u32,
            )
            .unwrap(),
            vec![attachment],
            crate::favorites::MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: "1".repeat(32),
                body_id: "2".repeat(32),
                summary_id: "3".repeat(32),
                created: 1_700_000_000,
            },
        )
        .unwrap()
    };
    let request = note()
        .encode_registration(p::bytes(1, b"fixture"), &state.own_username)
        .unwrap();
    let fields = p::decode(&request).unwrap();
    let xml = std::str::from_utf8(p::data(&fields, 6).unwrap()).unwrap();
    for replacing in [false, true] {
        let raw = if replacing {
            xml.replace("thumb.id", "wrong.id")
        } else {
            xml.to_owned()
        };
        let add = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 42)]).unwrap();
        let entry = p::message(&[
            p::uint(1, 42),
            p::uint(2, 0),
            p::bytes(3, raw.as_bytes()),
            p::uint(6, 1),
        ])
        .unwrap();
        let get = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &entry)]).unwrap();
        let (client, http, _, _) = scoped_fixture(
            vec![
                Ok(synthetic_business_reply(&state, 401, b"", &add)),
                Ok(synthetic_business_reply(&state, 402, b"", &get)),
            ],
            false,
        );
        assert_eq!(
            client
                .favorite_register_uploaded_mixed_note_guarded(note(), || Ok(()))
                .await
                .unwrap(),
            if replacing {
                NoteRegistration::AwaitingReadback { id: 42 }
            } else {
                NoteRegistration::Confirmed { id: 42 }
            }
        );
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            [
                "/cgi-bin/micromsg-bin/addfavitem",
                "/cgi-bin/micromsg-bin/batchgetfavitem"
            ]
        );
    }
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorite_register_uploaded_mixed_note_guarded(note(), || anyhow::bail!("revoked"))
        .await
        .is_err());
    assert!(http.seen_paths.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_structured_note_posts_once_and_reads_back_the_acknowledged_id() {
    use crate::favorites::{
        MixedNoteBlock, MixedNoteDocument, NoteDocumentUpload, NoteRegistration, UploadedMixedNote,
    };
    let state = client().export_account_state().unwrap();
    let document = MixedNoteDocument::new(
        "",
        &[
            MixedNoteBlock::Todo {
                text: "验收 & ready".into(),
                checked: true,
            },
            MixedNoteBlock::Divider,
        ],
    )
    .unwrap();
    let expected = concat!(
        "<html><head><meta charset=\"utf-8\"></head><body>",
        "<wn-todo checked=\"1\">验收 &amp; ready</wn-todo><hr/></body></html>",
    );
    assert_eq!(document.html(), expected.as_bytes());
    let digest = crate::crypto::md5_array(expected.as_bytes());
    let mut head = [0; 256];
    head[..expected.len()].copy_from_slice(expected.as_bytes());
    let source = "1".repeat(32);
    let body = "2".repeat(32);
    let summary = "3".repeat(32);
    let xml = format!(
        concat!(
            "<favitem type=\"18\"><desc>验收 &amp; ready</desc>",
            "<source sourcetype=\"6\" sourceid=\"{source}\"><fromusr>{owner}</fromusr>",
            "<createtime>1700000000</createtime></source>",
            "<datalist><dataitem datatype=\"8\" dataid=\"{body}\" htmlid=\"WeNoteHtmlFile\">",
            "<datafmt>htm</datafmt><cdn_dataurl>structured.fixture</cdn_dataurl>",
            "<cdn_datakey>06060606060606060606060606060606</cdn_datakey><fullmd5>{md5}</fullmd5>",
            "<head256md5>{head256}</head256md5><fullsize>{size}</fullsize></dataitem>",
            "<dataitem datatype=\"1\" dataid=\"{summary}\" htmlid=\"-1\">",
            "<datadesc>验收 &amp; ready</datadesc></dataitem></datalist></favitem>"
        ),
        source = source,
        body = body,
        summary = summary,
        owner = state.own_username,
        md5 = hex::encode(digest),
        head256 = hex::encode(crate::crypto::md5_array(&head)),
        size = expected.len(),
    );
    for conflicting in [false, true] {
        let note = UploadedMixedNote::bind(
            &document,
            NoteDocumentUpload::from_completed_transfer(
                "structured.fixture".into(),
                [6; 16],
                digest,
                expected.len() as u32,
            )
            .unwrap(),
            Vec::new(),
            crate::favorites::MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: source.clone(),
                body_id: body.clone(),
                summary_id: summary.clone(),
                created: 1_700_000_000,
            },
        )
        .unwrap();
        let content = if conflicting {
            xml.replace("验收 &amp; ready", "another topic")
        } else {
            xml.clone()
        };
        let add = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 42)]).unwrap();
        let entry = p::message(&[
            p::uint(1, 42),
            p::uint(2, 0),
            p::bytes(3, content.as_bytes()),
            p::uint(6, 1),
        ])
        .unwrap();
        let get = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &entry)]).unwrap();
        let mut replies = vec![
            Ok(synthetic_business_reply(&state, 401, b"", &add)),
            Ok(synthetic_business_reply(&state, 402, b"", &get)),
        ];
        let note = std::sync::Arc::new(note);
        if conflicting {
            let exact = p::message(&[
                p::uint(1, 42),
                p::uint(2, 0),
                p::bytes(3, xml.as_bytes()),
                p::uint(6, 1),
            ]).unwrap();
            let get = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &exact)]).unwrap();
            replies.push(Ok(synthetic_business_reply(&state, 402, b"", &get)));
        }
        let (client, http, _, _) = scoped_fixture(replies, false);
        assert_eq!(
            client
                .favorite_register_uploaded_mixed_note_guarded(note.clone(), || Ok(()))
                .await
                .unwrap(),
            if conflicting {
                NoteRegistration::AwaitingReadback { id: 42 }
            } else {
                NoteRegistration::Confirmed { id: 42 }
            }
        );
        let mut paths = vec![
            "/cgi-bin/micromsg-bin/addfavitem",
            "/cgi-bin/micromsg-bin/batchgetfavitem",
        ];
        if conflicting {
            let recovered = client.favorites_details_guarded(vec![42], || Ok(())).await.unwrap();
            assert!(matches!(recovered.as_slice(), [detail] if
                note.matches_readback(detail, 42, &state.own_username)));
            paths.push("/cgi-bin/micromsg-bin/batchgetfavitem");
        }
        assert_eq!(*http.seen_paths.lock().unwrap(), paths);
        let packets = http.seen_packets.lock().unwrap();
        for (index, packet) in packets.iter().enumerate() {
            let request = crate::business::split(packet).unwrap();
            let plain =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&plain).unwrap();
            if index == 0 {
                let raw = std::str::from_utf8(p::data(&fields, 6).unwrap()).unwrap();
                assert_eq!(raw.matches("<dataitem ").count(), 2);
                assert!(raw.contains("<desc>验收 &amp; ready</desc>"));
                assert!(raw.contains("structured.fixture"));
                assert!(!raw.contains("wn-todo") && !raw.contains("thumbnail"));
            } else {
                assert_eq!(p::data(&fields, 3).unwrap(), [42]);
            }
        }
    }
}

#[tokio::test]
async fn favorites_location_only_note_registers_without_a_separate_asset_upload() {
    use crate::favorites::{
        Detail, FavoriteNoteLocation, MixedNoteBlock, MixedNoteDocument, NoteDocumentUpload,
        NoteRegistration, UploadedMixedNote,
    };
    let state = client().export_account_state().unwrap();
    let owner = &state.own_username;
    let prior = Detail {
        id: 11,
        sequence: 17,
        updated: 1_699_000_000,
        deleted: false,
        content: format!(
            concat!(
                "<favitem type='6'><source><fromusr>{owner}</fromusr></source>",
                "<datatitle>Picked &amp; reviewed</datatitle>",
                "<locitem><lng>103.820</lng><lat>1.30</lat><scale>15</scale>",
                "<label>Market &amp; Street</label><poiname>会合处</poiname>",
                "<poiid>poi.fixture</poiid></locitem></favitem>"
            ),
            owner = owner,
        )
        .into_bytes(),
    };
    let location = FavoriteNoteLocation::from_favorite_detail(&prior).unwrap();
    let document = MixedNoteDocument::new("", &[MixedNoteBlock::Location(location)]).unwrap();
    const HTML: &str = concat!(
        "<html><head><meta charset=\"utf-8\"></head><body>",
        "<object data-type=\"6\" id=\"WeNote_1\" name=\"WeNote_1\" class=\"item item-\"></object>",
        "</body></html>"
    );
    const LOCATION_ID: &str = "4d23bd4f6ad75a3191c79fde660bc96a";
    const LOCATION_XML: &str = concat!(
        "<dataitem datatype=\"6\" dataid=\"4d23bd4f6ad75a3191c79fde660bc96a\" htmlid=\"WeNote_1\">",
        "<datatitle>Picked &amp; reviewed</datatitle>",
        "<locitem><lng>103.820</lng><lat>1.30</lat><scale>15</scale>",
        "<label>Market &amp; Street</label><poiname>会合处</poiname>",
        "<poiid>poi.fixture</poiid></locitem></dataitem>"
    );
    assert_eq!(document.html(), HTML.as_bytes());
    assert!(document.media().is_empty());
    let digest = crate::crypto::md5_array(HTML.as_bytes());
    let mut head = [0; 256];
    head[..HTML.len()].copy_from_slice(HTML.as_bytes());
    let source_id = "1".repeat(32);
    let body_id = "2".repeat(32);
    assert_ne!(LOCATION_ID, source_id);
    assert_ne!(LOCATION_ID, body_id);
    let bind = || {
        UploadedMixedNote::bind(
            &document,
            NoteDocumentUpload::from_completed_transfer(
                "location-note-body.fixture".into(),
                [5; 16],
                digest,
                HTML.len() as u32,
            )
            .unwrap(),
            Vec::new(),
            crate::favorites::MixedNoteIdentity {
                client_id: "41700000000".into(),
                source_id: source_id.clone(),
                body_id: body_id.clone(),
                summary_id: String::new(),
                created: 1_700_000_000,
            },
        )
        .unwrap()
    };
    let body_xml = format!(
        concat!(
            "<dataitem datatype=\"8\" dataid=\"{body}\" htmlid=\"WeNoteHtmlFile\">",
            "<datafmt>htm</datafmt><cdn_dataurl>location-note-body.fixture</cdn_dataurl>",
            "<cdn_datakey>05050505050505050505050505050505</cdn_datakey><fullmd5>{md5}</fullmd5>",
            "<head256md5>{head256}</head256md5><fullsize>{size}</fullsize></dataitem>"
        ),
        body = body_id,
        md5 = hex::encode(digest),
        head256 = hex::encode(crate::crypto::md5_array(&head)),
        size = HTML.len(),
    );
    let expected = format!(
        concat!(
            "<favitem type=\"18\"><source sourcetype=\"6\" sourceid=\"{source}\">",
            "<fromusr>{owner}</fromusr><createtime>1700000000</createtime></source>",
            "<datalist>{body}{location}</datalist></favitem>"
        ),
        source = source_id,
        owner = owner,
        body = body_xml,
        location = LOCATION_XML,
    );
    for replacement in [
        None,
        Some(("<scale>15</scale>", "<scale>16</scale>")),
        Some(("<scale>15</scale>", "<scale>15.0</scale>")),
        Some((
            "<poiname>会合处</poiname>",
            "<poiname>other point</poiname>",
        )),
        Some((LOCATION_ID, "5ed5c00d234501234501234501234501")),
    ] {
        let returned = match replacement {
            Some((old, new)) => {
                assert!(expected.contains(old));
                expected.replace(old, new)
            }
            None => expected.clone(),
        };
        let add = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 42)]).unwrap();
        let entry = p::message(&[
            p::uint(1, 42),
            p::uint(2, 0),
            p::bytes(3, returned.as_bytes()),
            p::uint(6, 1),
        ])
        .unwrap();
        let get = p::message(&[p::bytes(1, &[8, 0]), p::uint(2, 1), p::bytes(3, &entry)]).unwrap();
        let (client, http, _, _) = scoped_fixture(
            vec![
                Ok(synthetic_business_reply(&state, 401, b"", &add)),
                Ok(synthetic_business_reply(&state, 402, b"", &get)),
            ],
            false,
        );
        assert_eq!(
            client
                .favorite_register_uploaded_mixed_note_guarded(bind(), || Ok(()))
                .await
                .unwrap(),
            if replacement.is_none() {
                NoteRegistration::Confirmed { id: 42 }
            } else {
                NoteRegistration::AwaitingReadback { id: 42 }
            }
        );
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            [
                "/cgi-bin/micromsg-bin/addfavitem",
                "/cgi-bin/micromsg-bin/batchgetfavitem"
            ]
        );
        let packets = http.seen_packets.lock().unwrap();
        assert_eq!(packets.len(), 2);
        for (packet, cgi) in packets.iter().zip([401, 402]) {
            let request = crate::business::split(packet).unwrap();
            assert_eq!(request.cgi, cgi);
            let plain =
                crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
            let fields = p::decode(&plain).unwrap();
            if cgi == 401 {
                let raw = std::str::from_utf8(p::data(&fields, 6).unwrap()).unwrap();
                assert!(raw.contains(LOCATION_XML));
                assert!(raw.contains(&format!("<fromusr>{owner}</fromusr>")));
                assert_eq!(raw.matches("<dataitem ").count(), 2);
                assert_eq!(raw.matches("<cdn_dataurl>").count(), 1);
                assert_eq!(raw.matches("<cdn_datakey>").count(), 1);
                assert_eq!(raw.matches("<fullsize>").count(), 1);
                assert!(raw.contains("location-note-body.fixture"));
                assert!(!raw.contains("<desc>") && !raw.contains("<datadesc>"));
                assert!(!raw.contains("thumbnail") && !raw.contains("cdn_thumb"));
            } else {
                assert_eq!(p::data(&fields, 3).unwrap(), [42]);
            }
        }
    }
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorite_register_uploaded_mixed_note_guarded(bind(), || anyhow::bail!("revoked"))
        .await
        .is_err());
    assert!(http.seen_paths.lock().unwrap().is_empty());
    assert!(http.seen_packets.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_upload_profile_reads_only_bound_bootstrap_and_redacts_advanced_rules() {
    let initial = client().export_account_state().unwrap();
    let endpoint = p::bytes(1, b"8.8.8.8");
    let credential = p::buffer(b"fixture-credential-not-for-output");
    let group = p::message(&[
        p::uint(1, 7),
        p::uint(2, u64::from(initial.uin)),
        p::bytes(6, &endpoint),
        p::bytes(8, &credential),
    ])
    .unwrap();
    let table = |uin, rules: &[(u32, u32, u32, bool)]| {
        let mut rows = vec![p::uint(1, 7), p::uint(2, uin), p::bytes(7, &p::uint(1, 91))];
        rows.extend(rules.iter().map(|&(protocol, operation, id, extra)| {
            let mut row = vec![
                p::uint(1, 1),
                p::uint(2, u64::from(protocol)),
                p::uint(3, 10),
                p::uint(4, 10001),
                p::uint(5, u64::from(operation)),
                p::uint(6, u64::from(id)),
            ];
            if extra {
                row.push(p::uint(9, 1));
            }
            p::bytes(8, &p::message(&row).unwrap())
        }));
        p::buffer(&p::message(&rows).unwrap())
    };
    let fixtures = [
        (
            table(initial.uin.into(), &[(2, 1, 91, false)]),
            None,
            (true, false, false),
        ),
        (
            table(initial.uin.into(), &[(2, 2, 91, false)]),
            Some(table(567, &[(2, 1, 91, false), (8, 1, 91, false)])),
            (false, true, true),
        ),
        (
            table(initial.uin.into(), &[(2, 1, 87, false), (2, 1, 91, true)]),
            None,
            (false, false, true),
        ),
        (
            table(initial.uin.into(), &[(2, 1, 91, false), (2, 1, 91, false)]),
            None,
            (true, false, true),
        ),
    ];
    for (normal, safe, expected) in fixtures {
        let mut fields = vec![
            p::bytes(1, &[8, 0]),
            p::bytes(2, &group),
            p::bytes(5, &normal),
        ];
        if let Some(safe) = safe {
            fields.push(p::bytes(6, &safe));
        }
        let reply = p::message(&fields).unwrap();
        let (client, http, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&initial, 379, b"", &reply))],
            false,
        );
        let profile = client
            .favorite_upload_profile_guarded(|| Ok(()))
            .await
            .unwrap();
        assert_eq!(
            (
                profile.normal_candidate,
                profile.safe_candidate,
                profile.additional_configuration
            ),
            expected
        );
        assert!(!format!("{profile:?}").contains("credential"));
        assert!(!profile.safe_html_route_admitted);
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            ["/cgi-bin/micromsg-bin/getcdndns"]
        );
    }
    let bad = table(u64::from(initial.uin) + 1, &[(2, 1, 91, false)]);
    let reply =
        p::message(&[p::bytes(1, &[8, 0]), p::bytes(2, &group), p::bytes(5, &bad)]).unwrap();
    let (client, _, _, _) = scoped_fixture(
        vec![Ok(synthetic_business_reply(&initial, 379, b"", &reply))],
        false,
    );
    assert!(client
        .favorite_upload_profile_guarded(|| Ok(()))
        .await
        .is_err());
    let (client, http, _, _) = scoped_fixture(vec![], false);
    assert!(client
        .favorite_upload_profile_guarded(|| anyhow::bail!("revoked"))
        .await
        .is_err());
    assert!(http.seen_paths.lock().unwrap().is_empty());
}

#[tokio::test]
async fn favorites_safe_route_uses_safe_credentials_signed_priority_and_explicit_tls() {
    let initial = client().export_account_state().unwrap();
    let group = |uin: u64| {
        p::message(&[
            p::uint(1, 7),
            p::uint(2, uin),
            p::bytes(8, &p::buffer(b"group-fixture")),
        ])
        .unwrap()
    };
    let ip = |number: u32, bytes: [u8; 4]| p::uint(number, u64::from(u32::from_le_bytes(bytes)));
    let config = |id: u32, tls: bool, mode: &str| {
        let mut fields = vec![
            p::uint(1, u64::from(id)),
            p::uint(2, 507 + u64::from(id)),
            ip(
                3,
                if mode == "private" {
                    [192, 168, 1, 10]
                } else {
                    [1, 1, 1, 1]
                },
            ),
            ip(
                3,
                if mode == "repeated-slots" {
                    [1, 1, 1, 1]
                } else {
                    [8, 8, 8, 8]
                },
            ),
            ip(6, [9, 9, 9, 9]),
            ip(6, [1, 0, 0, 1]),
            p::uint(7, 443),
            p::bytes(8, &id.to_be_bytes()),
        ];
        match mode {
            "repeated-slots" => {
                fields.extend([ip(3, [127, 0, 0, 1]), ip(6, [0, 0, 0, 0])]);
                for tag in [17, 18, 101, 102] {
                    fields.push(p::bytes(tag, b""));
                }
            }
            "resource-host" => fields.push(p::bytes(17, b"unverified.invalid")),
            "resource-unknown" => fields.push(p::bytes(97, b"")),
            "resource-wrong-wire" => fields.push(p::uint(18, 0)),
            "too-many-slots" => fields.extend(std::iter::repeat_n(ip(3, [8, 8, 8, 8]), 31)),
            "short-zone" => {
                fields.remove(5);
            }
            "no-front-id" => {
                fields.remove(1);
            }
            "no-front-auth" => {
                fields.pop();
            }
            _ => {}
        }
        if tls {
            fields.push(p::uint(21, 1));
        }
        // The SDK skips these two slots. Exercise both successful HTML/video
        // selection and failure cases with the same opaque data present.
        if id == 2 {
            fields.extend([
                p::uint(19, 1),
                p::bytes(19, b"untrusted.invalid"),
                p::bytes(20, b"not-a-credential"),
            ]);
        }
        if mode == "truncated-resource-field" {
            let mut incomplete = p::bytes(19, b"ab");
            incomplete.pop();
            fields.push(incomplete);
        }
        p::bytes(7, &p::message(&fields).unwrap())
    };
    let rule = |priority: i32, id: u32, protocol: u32, app: u32, filetype: u64| {
        let mut parts = vec![
            p::uint(1, priority as i64 as u64),
            p::uint(2, u64::from(protocol)),
        ];
        if app != 0 {
            parts.push(p::uint(3, u64::from(app)));
        }
        parts.extend([
            p::uint(4, filetype),
            p::uint(5, 1),
            p::uint(6, u64::from(id)),
        ]);
        p::bytes(8, &p::message(&parts).unwrap())
    };
    let reply = |mode| {
        let sni_row = |protocol, name: &[u8]| {
            p::bytes(
                18,
                &p::message(&[p::uint(1, protocol), p::bytes(2, name)]).unwrap(),
            )
        };
        let ipv6 = p::bytes(
            10,
            &p::message(&[
                // The same ID as the selected IPv4 row, with different endpoints
                // and material, must not override or supply the IPv4 route.
                p::uint(1, 2),
                p::uint(2, 999),
                p::bytes(3, b"2001:db8::1234"),
                p::bytes(6, b"2001:db8::5678"),
                p::bytes(8, b"synthetic-ipv6-credential"),
                p::uint(21, 1),
            ])
            .unwrap(),
        );
        let mut rows = vec![
            p::uint(1, 7),
            p::uint(2, if mode == "wrong-uin" { 124 } else { 123 }),
            if mode == "bad-address-report" {
                p::bytes(9, b"fixture.invalid")
            } else {
                ip(9, [192, 168, 1, 10]) // observational only, never dialed
            },
            config(1, true, ""),
            config(2, !matches!(mode, "cleartext" | "ipv6-cleartext"), mode),
            rule(1, 1, 2, 10, 10001),
            rule(
                -1,
                2,
                match mode {
                    "other-protocol" => 8,
                    "unspecified-protocol" => 0,
                    _ => 2,
                },
                0,
                10001,
            ),
        ];
        if mode == "ambiguous" {
            rows.push(rule(-1, 1, 2, 10, 10001));
        }
        if matches!(
            mode,
            "explicit-video"
                | "ipv6-explicit-video"
                | "combined-storage-profile"
                | "wildcard-video"
        ) {
            rows.push(rule(
                -2,
                1,
                2,
                10,
                if mode == "wildcard-video" { 0 } else { 10002 },
            ));
        }
        if matches!(mode, "invalid-video-winner" | "tied-video") {
            rows.push(rule(-2, 1, 2, 10, 10002));
            if mode == "invalid-video-winner" {
                rows.push(config(3, false, ""));
                rows.push(rule(-3, 3, 2, 10, 0));
            } else {
                rows.push(rule(-2, 2, 2, 10, 0));
            }
        }
        if mode == "extra" {
            rows.push(p::bytes(13, b"extension-not-supported"));
        }
        if mode == "dial-context" {
            rows.push(p::bytes(11, b"override-not-supported"));
        }
        match mode {
            "combined-storage-profile" => {
                rows.extend([
                    ipv6,
                    p::uint(14, 1),
                    p::bytes(15, b"\x00download-metadata"),
                    sni_row(2, b"SH1.CDN.Weixin.QQ.COM."),
                    sni_row(509, b"unused.example.invalid"),
                ]);
            }
            "unrelated-sni" => rows.push(sni_row(8, b"unused.example.invalid")),
            "unapproved-sni" => rows.push(sni_row(2, b"wxapp.tc.qq.com.example.invalid")),
            "wrong-sni-wire" => rows.push(p::uint(18, 1)),
            "duplicate-sni" => rows.extend([
                sni_row(2, b"superseded.example.invalid"),
                sni_row(2, b"sni.wxapp.tc.qq.com"),
            ]),
            "sni-last-unapproved" => rows.extend([
                sni_row(2, b"sni.wxapp.tc.qq.com"),
                sni_row(2, b"marscdnbypass-wxapp.tc.qq.com"),
            ]),
            "sni-optional-extensions" => rows.push(p::bytes(
                18,
                &p::message(&[
                    p::bytes(1, b"unknown-wire"),
                    p::uint(1, 2),
                    p::bytes(2, b"edge.cdn.wechat.com"),
                    p::uint(2, 0),
                    p::uint(30, 1),
                ])
                .unwrap(),
            )),
            "sni-empty-override" => rows.push(sni_row(2, b"")),
            "sni-malformed-row" => rows.push(p::bytes(18, &[0x80])),
            "ipv6-coexists" | "ipv6-cleartext" | "ipv6-explicit-video" | "ipv6-with-extension" => {
                rows.push(ipv6);
                if mode == "ipv6-with-extension" {
                    rows.push(p::bytes(13, b"extension-not-supported"));
                }
            }
            "ipv6-only" => {
                rows = vec![
                    p::uint(1, 7),
                    p::uint(2, 123),
                    rule(-1, 2, 2, 10, 10001),
                    ipv6,
                ];
            }
            "ipv6-invalid-row" => rows.push(p::bytes(10, &[0x80])),
            "ipv6-invalid-wire" => rows.push(p::uint(10, 0)),
            "ipv6-row-budget" => rows.extend(std::iter::repeat_n(ipv6, 65)),
            "ipv6-flag-true" => rows.extend([ipv6, p::uint(14, 1)]),
            "route-flag-false" => rows.push(p::uint(14, 0)),
            "route-flag-noncanonical" => rows.push(p::uint(14, 2)),
            "route-flag-invalid-wire" => rows.push(p::bytes(14, b"")),
            "route-flag-duplicate" => rows.extend([p::uint(14, 0), p::uint(14, 1)]),
            "empty-dial-context" => rows.push(p::bytes(15, b"")),
            "safe-download-reserve" => rows.push(p::bytes(15, b"\x00download-metadata")),
            "safe-reserve-other-wire" => rows.push(p::uint(15, 0)),
            "safe-reserve-duplicate" => rows.extend([p::bytes(15, b""), p::bytes(15, b"opaque")]),
            _ => {}
        }
        let table = p::buffer(&p::message(&rows).unwrap());
        let mut fields = vec![
            p::bytes(1, &[8, 0]),
            p::bytes(2, &group(u64::from(initial.uin))),
        ];
        if mode != "no-safe-group" {
            fields.push(p::bytes(7, &group(123)));
        }
        if matches!(
            mode,
            "inherited-dial-context"
                | "inherited-download-reserve"
                | "combined-storage-profile"
                | "inherited-reserve-duplicate"
                | "inherited-reserve-other-wire"
        ) {
            let mut other = vec![p::uint(1, 7), p::uint(2, u64::from(initial.uin))];
            match mode {
                "inherited-dial-context" => other.push(p::bytes(11, b"override-not-supported")),
                "inherited-reserve-other-wire" => other.push(p::uint(15, 0)),
                "inherited-reserve-duplicate" | "combined-storage-profile" => {
                    other.extend([p::bytes(15, b"one"), p::bytes(15, b"two")]);
                }
                _ => other.push(p::bytes(15, b"synthetic-normal-download-metadata")),
            }
            fields.push(p::bytes(5, &p::buffer(&p::message(&other).unwrap())));
        }
        if mode != "no-safe-table" {
            fields.push(p::bytes(6, &table));
        }
        p::message(&fields).unwrap()
    };
    for mode in [
        "ok",
        "other-protocol",
        "unspecified-protocol",
        "wrong-uin",
        "cleartext",
        "private",
        "repeated-slots",
        "truncated-resource-field",
        "resource-host",
        "resource-unknown",
        "resource-wrong-wire",
        "too-many-slots",
        "short-zone",
        "no-front-id",
        "no-front-auth",
        "ambiguous",
        "extra",
        "ipv6-coexists",
        "ipv6-only",
        "ipv6-cleartext",
        "ipv6-invalid-row",
        "ipv6-invalid-wire",
        "ipv6-row-budget",
        "ipv6-with-extension",
        "ipv6-flag-true",
        "route-flag-false",
        "route-flag-noncanonical",
        "route-flag-invalid-wire",
        "route-flag-duplicate",
        "dial-context",
        "empty-dial-context",
        "safe-download-reserve",
        "inherited-download-reserve",
        "combined-storage-profile",
        "unrelated-sni",
        "unapproved-sni",
        "wrong-sni-wire",
        "duplicate-sni",
        "sni-last-unapproved",
        "sni-optional-extensions",
        "sni-empty-override",
        "sni-malformed-row",
        "safe-reserve-other-wire",
        "safe-reserve-duplicate",
        "inherited-reserve-other-wire",
        "inherited-reserve-duplicate",
        "bad-address-report",
        "inherited-dial-context",
        "no-safe-group",
        "no-safe-table",
    ] {
        let raw = reply(mode);
        let (client, http, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&initial, 379, b"", &raw))],
            false,
        );
        let outcome = client.favorite_safe_route_guarded(|| Ok(())).await;
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            ["/cgi-bin/micromsg-bin/getcdndns"]
        );
        if matches!(
            mode,
            "ok" | "repeated-slots"
                | "other-protocol"
                | "empty-dial-context"
                | "ipv6-coexists"
                | "ipv6-flag-true"
                | "route-flag-false"
                | "safe-download-reserve"
                | "inherited-download-reserve"
                | "safe-reserve-other-wire"
                | "safe-reserve-duplicate"
                | "inherited-reserve-other-wire"
                | "inherited-reserve-duplicate"
                | "combined-storage-profile"
                | "unrelated-sni"
                | "wrong-sni-wire"
                | "duplicate-sni"
                | "sni-optional-extensions"
                | "sni-empty-override"
        ) {
            let route = outcome.unwrap();
            let id: u32 = if mode == "other-protocol" { 1 } else { 2 };
            assert_eq!(route.config().uin, 123);
            assert_eq!(route.config().auth_key, id.to_be_bytes());
            assert_eq!(
                route.tls_name(),
                match mode {
                    "combined-storage-profile" => "sh1.cdn.weixin.qq.com",
                    "duplicate-sni" => "sni.wxapp.tc.qq.com",
                    "sni-optional-extensions" => "edge.cdn.wechat.com",
                    _ => "wxapp.tc.qq.com",
                }
            );
            assert_eq!(
                route.config().server_ips,
                [
                    "1.1.1.1".parse::<std::net::Ipv4Addr>().unwrap(),
                    (if mode == "repeated-slots" {
                        "1.1.1.1"
                    } else {
                        "8.8.8.8"
                    })
                    .parse::<std::net::Ipv4Addr>()
                    .unwrap()
                ]
            );
            assert_eq!(
                route.matched_predicates(),
                [2, if mode == "other-protocol" { 10 } else { 0 }, 10001, 1]
            );
        } else {
            assert!(outcome.is_err(), "{mode}");
        }
        {
            use crate::favorites::FavoriteHtmlRouteCheck as Stage;
            let (client, _, _, _) = scoped_fixture(
                vec![Ok(synthetic_business_reply(&initial, 379, b"", &raw))],
                false,
            );
            let profile = client.favorite_upload_profile_guarded(|| Ok(())).await;
            if mode == "truncated-resource-field" {
                assert!(
                    profile.is_err(),
                    "Malformed resource must not produce a profile"
                );
                continue;
            }
            let profile = profile.unwrap();
            let expected = match mode {
                "ok"
                | "repeated-slots"
                | "other-protocol"
                | "empty-dial-context"
                | "ipv6-coexists"
                | "ipv6-flag-true"
                | "route-flag-false"
                | "safe-download-reserve"
                | "inherited-download-reserve"
                | "safe-reserve-other-wire"
                | "safe-reserve-duplicate"
                | "inherited-reserve-other-wire"
                | "inherited-reserve-duplicate"
                | "combined-storage-profile"
                | "unrelated-sni"
                | "wrong-sni-wire"
                | "duplicate-sni"
                | "sni-optional-extensions"
                | "sni-empty-override" => Stage::Admitted,
                "unapproved-sni" | "sni-last-unapproved" => Stage::TlsNameNotApproved,
                "sni-malformed-row" => Stage::TlsNameRecords,
                "route-flag-noncanonical" | "route-flag-invalid-wire" | "route-flag-duplicate" => {
                    Stage::RouteTableExtension(14)
                }
                "no-safe-group" => Stage::SafeGroup,
                "no-safe-table" => Stage::RouteTableNotProvided,
                "wrong-uin" => Stage::RouteTableBinding,
                "extra" | "ipv6-with-extension" => Stage::RouteTableExtension(13),
                "ipv6-invalid-row" | "ipv6-invalid-wire" | "ipv6-row-budget" => {
                    Stage::RouteTableExtension(10)
                }
                "dial-context" => Stage::RouteTableExtension(11),
                "bad-address-report" => Stage::RouteTableAddressReport,
                "inherited-dial-context" => Stage::InheritedDialPolicy(11),
                "unspecified-protocol" | "ambiguous" | "ipv6-only" => Stage::RuleSelection,
                "cleartext" | "ipv6-cleartext" => Stage::TlsFront,
                "private" | "too-many-slots" => Stage::FrontAddress(3),
                "short-zone" => Stage::FrontAddress(6),
                "no-front-id" => Stage::FrontIdentity,
                "no-front-auth" => Stage::FrontCredential,
                "resource-host" => Stage::FrontExtension(17),
                "resource-wrong-wire" => Stage::FrontExtension(18),
                "resource-unknown" => Stage::FrontExtension(97),
                _ => unreachable!(),
            };
            assert_eq!(profile.html_route_check, Some(expected), "{mode}");
            assert_eq!(
                profile.safe_html_route_admitted,
                expected == Stage::Admitted
            );
            if mode == "combined-storage-profile" {
                assert!(profile.safe_video_route_admitted);
            }
            if mode == "ok" || mode == "dial-context" {
                assert!(profile.safe_candidate);
                assert!(profile.additional_configuration);
            }
        }
    }
    for mode in [
        "ok",
        "explicit-video",
        "ipv6-explicit-video",
        "combined-storage-profile",
        "wildcard-video",
        "tied-video",
        "invalid-video-winner",
    ] {
        let raw = reply(mode);
        let (client, http, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&initial, 379, b"", &raw))],
            false,
        );
        let video = client
            .favorite_safe_media_route_guarded(true, || Ok(()))
            .await;
        assert_eq!(
            video.is_ok(),
            matches!(
                mode,
                "explicit-video"
                    | "ipv6-explicit-video"
                    | "combined-storage-profile"
                    | "wildcard-video"
            )
        );
        let (probe, _, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&initial, 379, b"", &raw))],
            false,
        );
        let profile = probe
            .favorite_upload_profile_guarded(|| Ok(()))
            .await
            .unwrap();
        use crate::favorites::FavoriteHtmlRouteCheck as Stage;
        let stage = match mode {
            "ok" | "tied-video" => Stage::RuleSelection,
            "invalid-video-winner" => Stage::TlsFront,
            _ => Stage::Admitted,
        };
        assert_eq!(profile.video_route_check, Some(stage), "{mode}");
        assert_eq!(profile.safe_video_route_admitted, video.is_ok(), "{mode}");
        if let Ok(route) = video {
            assert_eq!(route.filetype(), 10002);
            assert_eq!(
                route.matched_predicates(),
                [2, 10, if mode == "wildcard-video" { 0 } else { 10002 }, 1]
            );
            assert_eq!(
                route.tls_name(),
                if mode == "combined-storage-profile" {
                    "sh1.cdn.weixin.qq.com"
                } else {
                    "wxapp.tc.qq.com"
                }
            );
        }
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            ["/cgi-bin/micromsg-bin/getcdndns"]
        );
    }
}

#[tokio::test]
async fn favorites_note_read_uses_only_the_account_bound_safe_download_route() {
    let initial = client().export_account_state().unwrap();
    let owner = u64::from(initial.uin);
    let v = 7;
    let group = p::message(&[p::uint(1, v), p::uint(2, owner)]).unwrap();
    let safe_id = owner + 1;
    let safe = p::message(&[
        p::uint(1, v),
        p::uint(2, safe_id),
        p::bytes(8, &p::buffer(b"safe-group-fixture")),
    ])
    .unwrap();
    let ip = |field, addr| p::uint(field, u32::from_le_bytes(addr).into());
    let build = |direction: u64, filetype: u64, uin: u64, tls: bool, reserve: bool| {
        let config = p::message(&[
            p::uint(1, 11),
            p::uint(2, 23),
            ip(3, [1, 1, 1, 1]),
            ip(3, [8, 8, 8, 8]),
            ip(6, [9, 9, 9, 9]),
            ip(6, [1, 0, 0, 1]),
            p::bytes(8, b"safe-test-credential"),
            p::uint(21, u64::from(tls)),
        ])
        .unwrap();
        let rule = p::message(&[
            p::uint(1, 0),
            p::uint(2, 2),
            p::uint(3, 10),
            p::uint(4, filetype),
            p::uint(5, direction),
            p::uint(6, 11),
        ])
        .unwrap();
        let mut fields = vec![
            p::uint(1, v),
            p::uint(2, uin),
            p::bytes(7, &config),
            p::bytes(8, &rule),
        ];
        if reserve {
            fields.push(p::bytes(15, b"synthetic-download-metadata"));
        }
        p::buffer(&p::message(&fields).unwrap())
    };
    for (field, direction, filetype, video, uin, tls, reserve, ok) in [
        (6, 2, 10001, false, safe_id, true, false, true),
        (6, 2, 10002, true, safe_id, true, false, true),
        (6, 2, 10001, true, safe_id, true, false, false),
        (6, 2, 10002, false, safe_id, true, false, false),
        (6, 1, 10001, false, safe_id, true, false, false),
        (6, 2, 10001, false, owner, true, false, false),
        (6, 2, 10001, false, safe_id, false, false, false),
        (5, 2, 10001, false, safe_id, true, false, false),
        (6, 2, 10001, false, safe_id, true, true, false),
    ] {
        let raw = p::message(&[
            p::bytes(1, &[8, 0]),
            p::bytes(2, &group),
            p::bytes(field, &build(direction, filetype, uin, tls, reserve)),
            p::bytes(7, &safe),
        ])
        .unwrap();
        let (client, http, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&initial, 379, b"", &raw))],
            false,
        );
        let result = client
            .favorite_original_read_route_guarded(video, || Ok(()))
            .await;
        assert_eq!(result.is_ok(), ok);
        if let Ok(route) = result {
            assert_eq!(route.config().uin, safe_id);
            assert_eq!(route.config().auth_key, b"safe-test-credential");
            assert_eq!(route.filetype(), filetype as u32);
            assert_eq!(route.matched_predicates(), [2, 10, filetype as u32, 2]);
        }
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            ["/cgi-bin/micromsg-bin/getcdndns"]
        );
    }
}

#[tokio::test]
async fn favorites_sight_route_requires_exact_signed_priority_safe_owner_and_tls() {
    let state = client().export_account_state().unwrap();
    let owner = u64::from(state.uin);
    let safe_id = owner + 91;
    let ip = |field, addr| p::uint(field, u32::from_le_bytes(addr).into());
    let rule = |priority, predicates: [u64; 4]| {
        p::bytes(
            8,
            &p::message(&[
                p::int32(1, priority),
                p::uint(2, predicates[0]),
                p::uint(3, predicates[1]),
                p::uint(4, predicates[2]),
                p::uint(5, predicates[3]),
                p::uint(6, 11),
            ])
            .unwrap(),
        )
    };
    let exact = [2, 10, 6, 2];
    let bootstrap = |mode: &str| {
        let group = p::message(&[
            p::uint(1, 7),
            p::uint(
                2,
                if mode == "wrong-owner" {
                    owner + 1
                } else {
                    owner
                },
            ),
        ])
        .unwrap();
        let safe = p::message(&[
            p::uint(1, if mode == "wrong-safe-version" { 8 } else { 7 }),
            p::uint(
                2,
                if mode == "missing-safe-id" {
                    0
                } else {
                    safe_id
                },
            ),
            p::bytes(
                8,
                &p::buffer(if mode == "empty-group-auth" {
                    b""
                } else {
                    b"fixture-group-auth"
                }),
            ),
        ])
        .unwrap();
        let config = p::message(&[
            p::uint(1, 11),
            p::uint(2, 23),
            ip(3, [1, 1, 1, 1]),
            ip(3, [8, 8, 8, 8]),
            ip(6, [9, 9, 9, 9]),
            ip(6, [1, 0, 0, 1]),
            p::bytes(
                8,
                if mode == "empty-route-auth" {
                    b""
                } else {
                    b"fixture-route-auth"
                },
            ),
            p::uint(21, u64::from(mode != "wrong-tls")),
        ])
        .unwrap();
        let mut table = vec![
            p::uint(1, 7),
            p::uint(
                2,
                if mode == "wrong-table-uin" {
                    owner
                } else {
                    safe_id
                },
            ),
            p::bytes(7, &config),
        ];
        match mode {
            "file-download-only" => table.push(rule(-2, [2, 10, 10001, 2])),
            "video-download-only" => table.push(rule(-2, [2, 10, 10002, 2])),
            "sight-upload-only" => table.push(rule(-2, [2, 10, 6, 1])),
            "different-scene" => table.push(rule(-2, [2, 8, 6, 2])),
            "different-app-protocol" => table.push(rule(-2, [8, 10, 6, 2])),
            "filetype-wildcard-only" => table.push(rule(-2, [2, 10, 0, 2])),
            _ => table.push(rule(-2, exact)),
        }
        match mode {
            "weaker-wildcard" => table.insert(3, rule(-1, [2, 10, 0, 2])),
            "stronger-filetype-wildcard" => table.push(rule(-3, [2, 10, 0, 2])),
            "stronger-scene-wildcard" => table.push(rule(-3, [2, 0, 6, 2])),
            "stronger-app-protocol-wildcard" => table.push(rule(-3, [0, 10, 6, 2])),
            "stronger-direction-wildcard" => table.push(rule(-3, [2, 10, 6, 0])),
            "tied-wildcard" => table.push(rule(-2, [2, 10, 0, 2])),
            _ => {}
        }
        let mut response = vec![
            p::bytes(1, &[8, 0]),
            p::bytes(2, &group),
            p::bytes(
                if mode == "ordinary-only" { 5 } else { 6 },
                &p::buffer(&p::message(&table).unwrap()),
            ),
        ];
        if mode != "missing-safe-group" {
            response.push(p::bytes(7, &safe));
        }
        p::message(&response).unwrap()
    };
    for mode in [
        "exact",
        "weaker-wildcard",
        "stronger-filetype-wildcard",
        "stronger-scene-wildcard",
        "stronger-app-protocol-wildcard",
        "stronger-direction-wildcard",
        "tied-wildcard",
        "filetype-wildcard-only",
        "file-download-only",
        "video-download-only",
        "sight-upload-only",
        "different-scene",
        "different-app-protocol",
        "ordinary-only",
        "wrong-owner",
        "wrong-safe-version",
        "wrong-table-uin",
        "missing-safe-id",
        "empty-group-auth",
        "empty-route-auth",
        "missing-safe-group",
        "wrong-tls",
        "cancelled",
    ] {
        let raw = bootstrap(mode);
        let (client, http, _, _) = scoped_fixture(
            vec![Ok(synthetic_business_reply(&state, 379, b"", &raw))],
            false,
        );
        let route = client
            .favorite_sight_read_route_guarded(move || {
                anyhow::ensure!(mode != "cancelled", "review ended");
                Ok(())
            })
            .await;
        match mode {
            "exact" | "weaker-wildcard" => {
                let route = route.unwrap();
                assert_eq!(route.matched_predicates(), [2, 10, 6, 2]);
                assert_eq!(route.filetype(), 6);
                assert_eq!(route.config().uin, safe_id);
                assert_eq!(route.config().front_id, 23);
                assert_eq!(route.config().auth_key, b"fixture-route-auth");
            }
            _ => assert!(route.is_err(), "{mode}"),
        }
        let packets = http.seen_packets.lock().unwrap();
        if mode == "cancelled" {
            assert!(packets.is_empty());
            assert_eq!(http.responses.lock().unwrap().len(), 1);
            continue;
        }
        assert_eq!(
            *http.seen_paths.lock().unwrap(),
            ["/cgi-bin/micromsg-bin/getcdndns"]
        );
        assert_eq!(packets.len(), 1);
        let request = crate::business::split(&packets[0]).unwrap();
        assert_eq!(request.cgi, 379);
        let raw = crate::crypto::envelope_open(&request.payload, &state.request_key, b"").unwrap();
        let fields = p::decode(&raw).unwrap();
        assert_eq!(fields.len(), 1);
        assert_eq!(
            p::data(&fields, 1).unwrap(),
            crate::wire::base_request(&state.device, state.uin, 0).unwrap()
        );
    }
    let raw = bootstrap("exact");
    for video in [false, true] {
        let (client, _, _, _) = scoped_fixture(
            vec![
                Ok(synthetic_business_reply(&state, 379, b"", &raw)),
                Ok(synthetic_business_reply(&state, 379, b"", &raw)),
            ],
            false,
        );
        assert!(client
            .favorite_original_read_route_guarded(video, || Ok(()))
            .await
            .is_err());
        assert!(client
            .favorite_safe_media_route_guarded(video, || Ok(()))
            .await
            .is_err());
    }
}
