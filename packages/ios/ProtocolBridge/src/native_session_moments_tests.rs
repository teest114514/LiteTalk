use super::*;
use std::sync::atomic::AtomicUsize;
use std::time::Duration;
use wechat_protocol::{
    protobuf as p,
    transport::{
        AsyncByteStream, HttpRequest, HttpResponse, HttpTransport, StreamTransport, SystemClock,
        TransportFuture,
    },
    AuthSnapshot,
};

#[derive(Default)]
struct Closed {
    streams: AtomicUsize,
    http: AtomicUsize,
}
impl StreamTransport for Closed {
    fn connect<'a>(
        &'a self,
        _: &'a str,
        _: u16,
        _: Duration,
    ) -> TransportFuture<'a, anyhow::Result<Box<dyn AsyncByteStream>>> {
        self.streams.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(TransportError::Disconnected.into()) })
    }
}
impl HttpTransport for Closed {
    fn send<'a>(&'a self, _: HttpRequest) -> TransportFuture<'a, anyhow::Result<HttpResponse>> {
        self.http.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(TransportError::Disconnected.into()) })
    }
}
fn fixture() -> (NativeSession, Arc<Closed>, tokio::runtime::Runtime) {
    let closed = Arc::new(Closed::default());
    let options = NativeOptions::default();
    let state = AccountState {
        schema: 1,
        device: DeviceProfile {
            device_id: vec![b'A'; 16],
            device_type: "synthetic-device".into(),
            client_version: -227271398,
        },
        uin: 1,
        own_username: "fixture_account".into(),
        cookie: vec![],
        session_key: vec![1; 16],
        request_key: vec![2; 24],
        response_key: vec![3; 24],
        auto_auth_key: vec![],
        key_info: vec![],
        database_password: vec![],
        auth_snapshot: AuthSnapshot::default(),
        long_host: options.long_host.clone(),
        short_host: options.short_host.clone(),
    };
    let transport =
        ProtocolTransport::new(closed.clone(), closed.clone(), Arc::new(SystemClock::new()));
    let mut session = NativeSession::bind(state, options, transport, "fixture_account").unwrap();
    let raw = p::message(&[
        p::uint(1, 100),
        p::bytes(2, b"fixture_publisher"),
        p::uint(6, 0),
    ])
    .unwrap();
    assert!(session
        .moments
        .insert(wechat_protocol::moments::decode_post(&raw, "fixture_account").unwrap()));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .unwrap();
    (session, closed, runtime)
}
fn flag(value: bool) -> Arc<AtomicBool> {
    Arc::new(AtomicBool::new(value))
}

fn owned_delete_fixture(session: &mut NativeSession) {
    let raw = p::message(&[
        p::uint(1, 100),
        p::bytes(2, b"fixture_account"),
        p::uint(6, 0),
    ])
    .unwrap();
    assert!(session
        .moments
        .update_post(wechat_protocol::moments::decode_post(&raw, "fixture_account").unwrap()));
}

#[test]
fn own_post_delete_archive_retains_raw_and_ack_under_the_same_account() {
    let (mut session, closed, _) = fixture();
    owned_delete_fixture(&mut session);
    let old = session.moments_record("100").unwrap();
    let raw = session.moments.posts[&100].raw.clone();
    assert!(session.moments.mark_delete_accepted(100, "fixture_account"));
    let record = session.moments_record("100").unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&record).unwrap()["delete_accepted"],
        true
    );
    session.moments = crate::moments::State::default();
    session.restore_moments_record("100", &record).unwrap();
    assert_eq!(session.moments.posts[&100].raw, raw);
    assert!(session.moments.delete_accepted.contains(&100));
    session.restore_moments_record("100", &old).unwrap();
    assert!(session.moments.delete_accepted.contains(&100));
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
}

#[test]
fn own_post_delete_archive_rejects_foreign_ack_and_malformed_boolean_atomically() {
    let (mut session, _, _) = fixture();
    let original = session.moments.posts[&100].raw.clone();
    let bytes = session.moments_record("100").unwrap();
    let mut record: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    for flag in [
        serde_json::json!(true),
        serde_json::json!("true"),
        serde_json::json!(1),
        serde_json::Value::Null,
    ] {
        record["delete_accepted"] = flag;
        assert!(session
            .restore_moments_record("100", &serde_json::to_vec(&record).unwrap())
            .is_err());
        assert_eq!(session.moments.posts[&100].raw, original);
        assert!(session.moments.delete_accepted.is_empty());
    }
    record.as_object_mut().unwrap().remove("delete_accepted");
    session
        .restore_moments_record("100", &serde_json::to_vec(&record).unwrap())
        .unwrap();
    assert!(session.moments.delete_accepted.is_empty()); // Legacy record remains readable.
}

#[test]
fn own_post_delete_host_rejects_foreign_and_already_acknowledged_posts_without_io() {
    let (mut session, closed, rt) = fixture();
    let mut request = intent(&session);
    request.kind = "delete_post".into();
    let outcome = rt.block_on(session.moments_submit(request, flag(true), flag(true), flag(true)));
    assert_eq!(outcome["momentsOutcome"]["status"], "not_submitted");
    owned_delete_fixture(&mut session);
    assert!(session.moments.mark_delete_accepted(100, "fixture_account"));
    let mut request = intent(&session);
    request.kind = "delete_post".into();
    let outcome = rt.block_on(session.moments_submit(request, flag(true), flag(true), flag(true)));
    assert_eq!(outcome["momentsOutcome"]["status"], "not_submitted");
    assert!(session.moments.attempts.is_empty());
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
}
fn intent(session: &NativeSession) -> crate::moments::Intent {
    crate::moments::Intent {
        account: "fixture_account".into(),
        operation: "00112233-4455-6677-8899-aabbccddeeff".into(),
        post: "100".into(),
        version: crate::moments::State::version(&session.moments.posts[&100]),
        kind: "like".into(),
        content: String::new(),
        comment: None,
        reply_comment_id: None,
        reply_username: None,
    }
}

#[test]
fn moments_host_read_rejects_each_closed_authority_and_invalid_modes_before_transport() {
    let (mut session, closed, rt) = fixture();
    for (allowed, generation, scene) in [
        (false, true, true),
        (true, false, true),
        (true, true, false),
    ] {
        let result = rt.block_on(session.moments_feed(
            "refresh",
            flag(allowed),
            flag(generation),
            flag(scene),
        ));
        assert!(matches!(result, Err(SessionError::Terminal)));
    }
    for mode in ["more", "unknown"] {
        let result = rt.block_on(session.moments_feed(mode, flag(true), flag(true), flag(true)));
        assert!(matches!(result, Err(SessionError::InvalidPage)));
    }
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_host_write_rejects_each_closed_authority_stale_snapshot_and_account() {
    let (mut session, closed, rt) = fixture();
    for (allowed, generation, scene) in [
        (false, true, true),
        (true, false, true),
        (true, true, false),
    ] {
        let request = intent(&session);
        let result = rt.block_on(session.moments_submit(
            request,
            flag(allowed),
            flag(generation),
            flag(scene),
        ));
        assert_eq!(result["momentsOutcome"]["status"], "not_submitted");
    }
    for stale in [false, true] {
        let mut request = intent(&session);
        if stale {
            request.version = "old snapshot".into();
        } else {
            request.account = "other_account".into();
        }
        let result =
            rt.block_on(session.moments_submit(request, flag(true), flag(true), flag(true)));
        assert_eq!(
            result["momentsOutcome"]["reason"],
            "stale_or_invalid_intent"
        );
    }
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert!(session.moments.attempts.is_empty());
}

#[test]
fn moments_host_failed_detail_never_attempts_mutation_or_consumes_user_intent() {
    let (mut session, closed, rt) = fixture();
    let before = session.moments.view("fixture_account");
    let request = intent(&session);
    let result = rt.block_on(session.moments_submit(request, flag(true), flag(true), flag(true)));
    assert_eq!(result["momentsOutcome"]["status"], "not_submitted");
    assert_eq!(result["momentsOutcome"]["reason"], "readback_unavailable");
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert!(session.moments.attempts.is_empty());
    assert_eq!(session.moments.view("fixture_account"), before);
}

#[test]
fn moments_host_failed_read_keeps_cache_and_never_replays_or_bypasses_stopped_owner() {
    let (mut session, closed, rt) = fixture();
    let before = session.moments.view("fixture_account");
    let result = rt.block_on(session.moments_feed("refresh", flag(true), flag(true), flag(true)));
    assert!(matches!(result, Err(SessionError::TransportUnavailable)));
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(session.moments.view("fixture_account"), before);
    session.client.stop().unwrap();
    let request = intent(&session);
    let result = rt.block_on(session.moments_submit(request, flag(true), flag(true), flag(true)));
    assert_eq!(result["momentsOutcome"]["status"], "not_submitted");
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_media_job_requires_account_snapshot_index_and_live_permits() {
    let (mut session, closed, rt) = fixture();
    let xml=b"<TimeLineObject><ContentObject><mediaList><media><type>2</type><url>https://mmsns.qpic.cn/mmsns/fixture/0</url></media></mediaList></ContentObject></TimeLineObject>";
    let raw = p::message(&[
        p::uint(1, 100),
        p::bytes(2, b"fixture_publisher"),
        p::bytes(5, &p::buffer(xml)),
    ])
    .unwrap();
    assert!(session
        .moments
        .insert(wechat_protocol::moments::decode_post(&raw, "fixture_account").unwrap()));
    let make = || crate::moments_media::Input {
        account: "fixture_account".into(),
        generation: 1,
        post: "100".into(),
        version: crate::moments::State::version(&session.moments.posts[&100]),
        index: 0,
        preview: true,
        comment_index: None,
        comment_kind: None,
    };
    for which in [0, 1, 2] {
        let mut input = make();
        match which {
            0 => input.account = "other".into(),
            1 => input.version = "old".into(),
            _ => input.index = 9,
        }
        assert!(session.prepare_moments_media(&input).is_err());
    }
    let job = session.prepare_moments_media(&make()).unwrap();
    for (allowed, scope, transfer) in [
        (false, true, true),
        (true, false, true),
        (true, true, false),
    ] {
        assert!(matches!(
            rt.block_on(job.run(flag(allowed), flag(scope), flag(transfer))),
            Err(crate::moments_media::Failure {
                code: "cancelled",
                ..
            })
        ));
    }
    session.client.stop().unwrap();
    assert!(matches!(
        rt.block_on(job.run(flag(true), flag(true), flag(true))),
        Err(crate::moments_media::Failure {
            code: "cancelled",
            ..
        })
    ));
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_channels_capability_is_explicit_account_bound_and_revocable() {
    let (mut session, closed, rt) = fixture();
    let xml=b"<TimeLineObject><ContentObject><mediaList/><finderFeed><objectId>18446744073709551000</objectId><feedType>4</feedType><mediaCount>1</mediaCount><objectNonceId>12345678901234567890_0_fixture</objectNonceId><mediaList><media><mediaType>4</mediaType><url>https://wxapp.tc.qq.com/card-must-not-be-used</url></media></mediaList></finderFeed></ContentObject></TimeLineObject>";
    let raw = p::message(&[
        p::uint(1, 100),
        p::bytes(2, b"fixture_publisher"),
        p::bytes(5, &p::buffer(xml)),
    ])
    .unwrap();
    assert!(session
        .moments
        .insert(wechat_protocol::moments::decode_post(&raw, "fixture_account").unwrap()));
    let mut input = crate::moments_media::Input {
        account: "fixture_account".into(),
        generation: 1,
        post: "100".into(),
        version: crate::moments::State::version(&session.moments.posts[&100]),
        index: 0,
        preview: true,
        comment_index: None,
        comment_kind: None,
    };
    assert!(session.prepare_moments_media(&input).is_err()); // No movie prefetch for a missing cover.
    input.preview = false;
    let job = session.prepare_moments_media(&input).unwrap();
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0); // Admission performs no RPC or CDN read.
    for (allowed, scope, transfer) in [
        (false, true, true),
        (true, false, true),
        (true, true, false),
    ] {
        assert!(matches!(
            rt.block_on(job.run(flag(allowed), flag(scope), flag(transfer))),
            Err(crate::moments_media::Failure {
                code: "cancelled",
                ..
            })
        ));
    }
    assert!(matches!(
        rt.block_on(job.run(flag(true), flag(true), flag(true))),
        Err(crate::moments_media::Failure {
            code: "media_channels",
            stage: "resolve",
            ..
        })
    ));
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1); // Fresh authenticated lookup, not a card URL GET.
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    session.client.stop().unwrap();
    assert!(matches!(
        rt.block_on(job.run(flag(true), flag(true), flag(true))),
        Err(crate::moments_media::Failure {
            code: "cancelled",
            ..
        })
    ));
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_archive_records_bind_account_and_object_and_never_restore_inner_sessions() {
    let (mut session, closed, _) = fixture();
    let bytes = session.moments_record("100").unwrap();
    session.moments.posts.clear();
    assert!(session.restore_moments_record("101", &bytes).is_err());
    let mut other: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    other["account"] = serde_json::json!("another_account");
    assert!(session
        .restore_moments_record("100", &serde_json::to_vec(&other).unwrap())
        .is_err());
    session.restore_moments_record("100", &bytes).unwrap();
    session.moments.cursor.max_id = 100;
    session.moments.cursor.md5 = "fixture_md5".into();
    session.moments.cursor.session = vec![1, 2, 3];
    let cursor = session.moments_record("cursor").unwrap();
    assert!(!String::from_utf8_lossy(&cursor).contains("session"));
    session.moments = crate::moments::State::default();
    session.restore_moments_record("cursor", &cursor).unwrap();
    assert_eq!(session.moments.cursor.max_id, 100);
    assert!(session.moments.cursor.session.is_empty());
    assert!(!session.moments.can_load_more);
    assert!(session.moments.restored_cursor);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_archive_rederives_share_cards_and_dimensions_from_owned_raw_records() {
    let (mut session, closed, _) = fixture();
    let xml = br#"<TimeLineObject><sourceNickName>Fixture publisher</sourceNickName><ContentObject><contentStyle>3</contentStyle><title>Fixture article</title><contentUrl>https://mp.weixin.qq.com/s/fixture?sn=public</contentUrl><mediaList><media><type>2</type><url>https://mmsns.c2c.wechat.com/fixture?token=private</url><size width="900" height="1200"/></media></mediaList></ContentObject></TimeLineObject>"#;
    let raw = p::message(&[
        p::uint(1, 100),
        p::bytes(2, b"fixture_publisher"),
        p::bytes(5, &p::buffer(xml)),
    ])
    .unwrap();
    session.moments.posts.clear();
    session
        .moments
        .insert(wechat_protocol::moments::decode_post(&raw, "fixture_account").unwrap());
    let version = crate::moments::State::version(&session.moments.posts[&100]);
    let record = session.moments_record("100").unwrap();
    session.moments.posts.clear();
    session.restore_moments_record("100", &record).unwrap();
    let post = &session.moments.posts[&100];
    assert_eq!(crate::moments::State::version(post), version);
    assert_eq!(post.share.as_ref().unwrap().title, "Fixture article");
    assert_eq!(
        (post.media[0].width, post.media[0].height),
        (Some(900), Some(1200))
    );
    let view = session.moments.view("fixture_account");
    let printable = serde_json::to_string(&view).unwrap();
    assert!(printable.contains("https://mp.weixin.qq.com/s/fixture?sn=public"));
    assert!(!printable.contains("token=private"));
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
}

fn publish_intent(media_kind: &str) -> crate::moments::PublishIntent {
    crate::moments::PublishIntent {
        account: "fixture_account".into(),
        operation: "11111111-2222-3333-4444-555555555555".into(),
        client_id: "0123456789abcdef0123456789abcdef".into(),
        visibility: "only_me".into(),
        visible_users: vec![],
        visible_tag_ids: vec![],
        hidden_users: vec![],
        hidden_tag_ids: vec![],
        remind_users: vec![],
        location: None,
        content: "hello moments".into(),
        media_kind: media_kind.into(),
        video_duration_seconds: 0,
        wc_report_base64: None,
        cdn_rsa_key: None,
        video_multi_spec: None,
        platform_context: None,
        upload_scene: None,
        upload_file_type: None,
        header_selector: None,
        file_encrypted: false,
    }
}

#[test]
fn moments_publish_fails_closed_before_network_when_prerequisites_are_missing() {
    let (mut session, closed, rt) = fixture();

    // Invalid platform report override -> not_submitted, 0 network calls, attempt not consumed.
    let mut bad_report = publish_intent("none");
    bad_report.wc_report_base64 = Some("!!!".into());
    let no_report = rt.block_on(session.moments_publish(
        bad_report,
        &[],
        flag(true),
        flag(true),
        flag(true),
        None,
    ));
    assert_eq!(no_report["kind"], "moments_publish_outcome");
    assert_eq!(
        no_report["momentsPublishOutcome"]["status"],
        "not_submitted"
    );
    assert_eq!(
        no_report["momentsPublishOutcome"]["reason"],
        "invalid_platform_report"
    );
    assert!(session.moments.attempts.is_empty());

    // Mixed image+video explicitly rejected.
    let mixed = publish_intent("mixed");
    let mixed_out =
        rt.block_on(session.moments_publish(mixed, &[], flag(true), flag(true), flag(true), None));
    assert_eq!(
        mixed_out["momentsPublishOutcome"]["status"],
        "not_submitted"
    );
    assert_eq!(
        mixed_out["momentsPublishOutcome"]["reason"],
        "unsupported_mixed_media"
    );

    // Invalid RSA upload config override -> not_submitted / invalid_upload_config.
    let mut img_intent = publish_intent("images");
    img_intent.cdn_rsa_key = Some(crate::moments::PublishCdnRsaKey {
        version: "1".into(),
        modulus_hex: "not_hex".into(),
        exponent_hex: "010001".into(),
    });
    let img_out = rt.block_on(session.moments_publish(
        img_intent,
        &[&[0xff, 0xd8, 0xff, 0xd9]],
        flag(true),
        flag(true),
        flag(true),
        None,
    ));
    assert_eq!(img_out["momentsPublishOutcome"]["status"], "not_submitted");
    assert_eq!(
        img_out["momentsPublishOutcome"]["reason"],
        "invalid_upload_config"
    );

    // Invalid video_multi_spec override -> not_submitted / invalid_video_config.
    let mut vid_intent = publish_intent("video");
    vid_intent.video_multi_spec = Some(crate::moments::PublishVideoMultiSpec {
        quality_level: 0,
        raw_multi_spec: String::new(),
    });
    let vid_out = rt.block_on(session.moments_publish(
        vid_intent,
        &[b"mp4bytes", &[0xff, 0xd8, 0xff, 0xd9]],
        flag(true),
        flag(true),
        flag(true),
        None,
    ));
    assert_eq!(vid_out["momentsPublishOutcome"]["status"], "not_submitted");
    assert_eq!(
        vid_out["momentsPublishOutcome"]["reason"],
        "invalid_video_config"
    );

    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert_eq!(closed.streams.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_publish_handles_disconnect_and_blocks_replay() {
    // Default flow (no manual overrides): generates wc_report from platform_context/account state,
    // hits transport, fails cleanly on Closed before CGI submit -> not_submitted, no replay.
    let (mut session, closed, rt) = fixture();
    let intent = publish_intent("none");
    let first = rt.block_on(session.moments_publish(
        intent.clone(),
        &[],
        flag(true),
        flag(true),
        flag(true),
        None,
    ));
    assert_eq!(first["kind"], "moments_publish_outcome");
    assert_eq!(first["momentsPublishOutcome"]["status"], "not_submitted");
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
    assert!(session
        .moments
        .attempts
        .contains("11111111-2222-3333-4444-555555555555"));

    // Exact same operation UUID must never be replayed.
    let replay =
        rt.block_on(session.moments_publish(intent, &[], flag(true), flag(true), flag(true), None));
    assert_eq!(replay["momentsPublishOutcome"]["status"], "not_submitted");
    assert_eq!(
        replay["momentsPublishOutcome"]["reason"],
        "stale_or_invalid_intent"
    );
    assert_eq!(closed.streams.load(Ordering::SeqCst), 1);
    assert_eq!(closed.http.load(Ordering::SeqCst), 0);
}

#[test]
fn moments_forget_removes_post_and_publish_accepts_audience_and_reminders() {
    let (mut session, _, _) = fixture();
    assert!(session.moments.mark_remote_deleted(100));
    let record = session.moments_record("100").unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&record).unwrap()["remote_deleted"],
        true
    );
    let view = session.moments_forget("100").unwrap();
    assert_eq!(view["moments"]["posts"].as_array().unwrap().len(), 0);
    assert!(!session.moments.posts.contains_key(&100));
    assert!(!session.moments.remote_deleted.contains(&100));

    let mut visible = publish_intent("none");
    visible.visibility = "visible_to".into();
    visible.visible_users = vec!["friend_a".into()];
    visible.visible_tag_ids = vec![3];
    visible.remind_users = vec!["friend_a".into()];
    assert!(session
        .moments
        .accepts_publish(&visible, 0, "fixture_account")
        .is_ok());

    let mut bad_visible = visible.clone();
    bad_visible.visible_users.clear();
    bad_visible.visible_tag_ids.clear();
    assert_eq!(
        session
            .moments
            .accepts_publish(&bad_visible, 0, "fixture_account"),
        Err("invalid_visibility")
    );

    let mut with_loc = publish_intent("none");
    with_loc.location = Some(crate::moments::PublishLocation {
        city: "上海市".into(),
        poi_name: "外滩".into(),
        poi_address: "中山东一路".into(),
        country: "中国".into(),
        poi_address_name: "上海市".into(),
        latitude: 31.2304,
        longitude: 121.4737,
        poi_scale: 0.0,
        poi_info_url: String::new(),
        poi_classify_id: String::new(),
        poi_classify_type: 2,
        poi_clickable_status: 0,
    });
    assert!(session
        .moments
        .accepts_publish(&with_loc, 0, "fixture_account")
        .is_ok());

    let mut bad_loc = with_loc.clone();
    if let Some(loc) = bad_loc.location.as_mut() {
        loc.latitude = 120.0;
    }
    assert_eq!(
        session
            .moments
            .accepts_publish(&bad_loc, 0, "fixture_account"),
        Err("invalid_location")
    );

    let mut empty_loc = with_loc;
    if let Some(loc) = empty_loc.location.as_mut() {
        loc.city.clear();
        loc.poi_name.clear();
    }
    assert_eq!(
        session
            .moments
            .accepts_publish(&empty_loc, 0, "fixture_account"),
        Err("invalid_location")
    );
}
