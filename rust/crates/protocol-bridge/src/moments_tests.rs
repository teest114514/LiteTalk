use super::*;
use wechat_ext_moments::MomentComment;

fn post(id: u64) -> MomentPost {
    MomentPost {
        id: id.to_string(),
        publisher: "fixture_publisher".into(),
        nickname: "publisher".into(),
        created_at: 1,
        content: "ordinary post".into(),
        location: None,
        media_count: 0,
        media: vec![],
        media_issue: None,
        share: None,
        liked: Some(false),
        like_count: Some(0),
        comment_count: Some(0),
        likes: vec![],
        comments: vec![],
        delete_flag: 0,
        raw: id.to_be_bytes().to_vec(),
    }
}
fn page(ids: &[u64]) -> MomentsPage {
    MomentsPage {
        posts: ids.iter().map(|id| post(*id)).collect(),
        cursor: TimelineCursor {
            max_id: ids.last().copied().unwrap_or(0),
            md5: "first-cache".into(),
            session: vec![0xff],
            secondary_session: vec![0x80],
            ..Default::default()
        },
        unchanged: false,
    }
}
fn loaded() -> State {
    let mut state = State::default();
    state
        .apply_page(ReadMode::Refresh, page(&[100, 90]))
        .unwrap();
    state
}

#[test]
fn own_post_delete_requires_owned_selected_and_fresh_object_without_comment_payload() {
    let mut state = loaded();
    let mut selected = intent("delete_post");
    assert!(!state.accepts(&selected, "fixture_self"));
    let mut own = post(100);
    own.publisher = "fixture_self".into();
    state.update_post(own.clone());
    assert!(state.accepts(&selected, "fixture_self"));
    assert!(write_preflight(&selected, &own, "fixture_self").is_ok());
    assert_eq!(
        write_preflight(&selected, &post(100), "fixture_self"),
        Err("post_not_owned")
    );
    selected.comment = Some(7);
    assert!(!state.accepts(&selected, "fixture_self"));
    assert_eq!(
        write_preflight(&selected, &own, "fixture_self"),
        Err("invalid_action")
    );
    selected.comment = None;
    selected.content = "not a comment".into();
    assert!(!state.accepts(&selected, "fixture_self"));
    selected.content.clear();
    selected.post = "90".into();
    assert_eq!(
        write_preflight(&selected, &own, "fixture_self"),
        Err("target_changed")
    );
}

#[test]
fn own_post_delete_ack_retains_content_and_blocks_all_mutations_even_after_refresh() {
    let mut state = loaded();
    assert!(!state.mark_delete_accepted(999, "fixture_self"));
    assert!(!state.mark_delete_accepted(100, "fixture_self"));
    let mut own = post(100);
    own.publisher = "fixture_self".into();
    state.update_post(own.clone());
    let before = State::version(&own);
    assert!(state.mark_delete_accepted(100, "fixture_self"));
    assert_eq!(State::version(&state.posts[&100]), before);
    assert_eq!(
        state.view("fixture_self")["posts"][0]["delete_accepted"],
        true
    );
    assert_eq!(state.posts[&100].content, "ordinary post");
    for kind in ["delete_post", "like", "unlike", "comment", "delete_comment"] {
        assert!(!state.accepts(&intent(kind), "fixture_self"));
    }
    assert!(state.update_post(own)); // Delayed content does not erase the ACK.
    assert!(state.delete_accepted.contains(&100));
    assert!(!state.update_post(post(100))); // An identity contradiction is not accepted.
    state.apply_page(ReadMode::Refresh, page(&[110])).unwrap();
    assert!(state.delete_accepted.contains(&100));
    assert!(!state.delete_accepted.contains(&90)); // Missing rows are never tombstones.
}
fn intent(kind: &str) -> Intent {
    Intent {
        account: "fixture_self".into(),
        operation: "00112233-4455-6677-8899-aabbccddeeff".into(),
        post: "100".into(),
        version: State::version(&post(100)),
        kind: kind.into(),
        content: if kind == "comment" {
            "ordinary comment".into()
        } else {
            String::new()
        },
        comment: if kind == "delete_comment" {
            Some(-7)
        } else {
            None
        },
        reply_comment_id: None,
        reply_username: None,
    }
}
fn comment(id: i32, author: &str, content: &str) -> MomentComment {
    MomentComment {
        id: Some(id),
        username: author.into(),
        nickname: author.into(),
        content: content.into(),
        created_at: 10,
        reply_username: None,
        reply_comment_id: None,
        images: Vec::new(),
        emojis: Vec::new(),
    }
}

#[test]
fn cursor_admission_keeps_sessions_but_never_invents_first_page_hash() {
    let mut state = State::default();
    state.cursor.md5 = "orphan hash".into();
    state.cursor.session = vec![0xff];
    let cursor = state.request_cursor(ReadMode::Refresh).unwrap();
    assert_eq!((cursor.max_id, cursor.filter_id), (0, 0));
    assert!(cursor.md5.is_empty());
    assert_eq!(cursor.session, [0xff]);
    assert_eq!(state.cursor.md5, "orphan hash");
    assert!(state.request_cursor(ReadMode::More).is_none());
    assert!(ReadMode::parse("send").is_none());
    let state = loaded();
    let first = state.request_cursor(ReadMode::Refresh).unwrap();
    assert_eq!(first.md5, "first-cache");
    assert_eq!(first.max_id, 0);
    assert_eq!(state.request_cursor(ReadMode::More).unwrap().max_id, 90);
}

#[test]
fn refresh_retains_history_and_attempts_and_uses_wire_tail_not_sorted_minimum() {
    let mut state = loaded();
    state.attempts.insert("previous".into());
    state
        .apply_page(ReadMode::Refresh, page(&[80, 110]))
        .unwrap();
    assert_eq!(
        state.posts.keys().copied().collect::<Vec<_>>(),
        [80, 90, 100, 110]
    );
    assert_eq!(state.cursor.max_id, 110);
    assert_eq!(state.visited.len(), 1);
    assert!(state.attempts.contains("previous"));
    let view = state.view("fixture_self");
    assert_eq!(view["posts"][0]["id"], "110");
    assert!(view["posts"][0].get("raw").is_none());
    assert!(view.get("cursor").is_none());
}

#[test]
fn unchanged_refresh_keeps_all_loaded_pages_and_paging_anchor() {
    let mut state = loaded();
    state.apply_page(ReadMode::More, page(&[80, 70])).unwrap();
    let mut cache = page(&[]);
    cache.unchanged = true;
    cache.cursor.session = vec![];
    state.apply_page(ReadMode::Refresh, cache).unwrap();
    assert_eq!(state.posts.len(), 4);
    assert_eq!(state.cursor.max_id, 70);
    assert!(state.can_load_more);
    assert!(state.cursor.session.is_empty());
    assert_eq!(state.cursor.secondary_session, [0x80]);
    let mut empty = State::default();
    let mut cache = page(&[]);
    cache.unchanged = true;
    assert_eq!(
        empty.apply_page(ReadMode::Refresh, cache),
        Err(PageError::Invalid)
    );
}

#[test]
fn more_merges_overlap_without_changing_the_server_boundary() {
    let mut state = loaded();
    state.apply_page(ReadMode::More, page(&[90, 80])).unwrap();
    assert_eq!(state.posts.len(), 3);
    assert_eq!(state.cursor.max_id, 80);
    assert_eq!(state.cursor.session, [0xff]);
    assert_eq!(state.visited.len(), 2);
}

#[test]
fn repeated_or_cyclic_page_does_not_replace_feed_or_continuation() {
    let mut state = loaded();
    let before = state.view("fixture_self");
    assert_eq!(
        state.apply_page(ReadMode::More, page(&[90])),
        Err(PageError::Invalid)
    );
    assert_eq!(state.cursor.max_id, 90);
    assert_eq!(state.posts.len(), before["posts"].as_array().unwrap().len());
    assert!(!state.can_load_more);
    let mut state = loaded();
    state.apply_page(ReadMode::More, page(&[80])).unwrap();
    assert_eq!(
        state.apply_page(ReadMode::More, page(&[90])),
        Err(PageError::Invalid)
    );
    assert_eq!(state.cursor.max_id, 80);
}

#[test]
fn empty_page_stops_only_this_paging_round_without_claiming_eof() {
    let mut state = loaded();
    let mut empty = page(&[]);
    empty.cursor.max_id = 90;
    state.apply_page(ReadMode::More, empty).unwrap();
    assert_eq!(state.posts.len(), 2);
    assert!(!state.can_load_more);
    assert!(!state.limited);
    assert!(state.view("fixture_self").get("eof").is_none());
    assert!(state.request_cursor(ReadMode::Refresh).is_some());
}

#[test]
fn page_count_limit_is_atomic_and_stops_more_without_resetting_cache() {
    let mut state = loaded();
    let original = state.cursor.session.clone();
    let ids = (1..=501).collect::<Vec<_>>();
    assert_eq!(
        state.apply_page(ReadMode::Refresh, page(&ids)),
        Err(PageError::Limit)
    );
    assert_eq!(state.posts.len(), 2);
    assert_eq!(state.cursor.max_id, 90);
    assert_eq!(state.cursor.session, original);
    assert!(state.limited);
    assert!(!state.can_load_more);
}

#[test]
fn json_expansion_and_raw_memory_limits_preserve_previous_snapshot() {
    let mut state = loaded();
    let mut oversized = page(&[80, 70, 60, 50]);
    for post in &mut oversized.posts {
        post.content = "\0".repeat(65536);
    }
    assert_eq!(
        state.apply_page(ReadMode::More, oversized),
        Err(PageError::Limit)
    );
    assert_eq!(state.posts.len(), 2);
    assert_eq!(state.cursor.max_id, 90);
    let mut oversized = page(&[80]);
    oversized.posts[0].raw = vec![0; MAX_RAW_BYTES + 1];
    assert_eq!(
        state.apply_page(ReadMode::Refresh, oversized),
        Err(PageError::Limit)
    );
    assert_eq!(state.posts.len(), 2);
}

#[test]
fn post_readback_update_does_not_move_paging_cursor_and_refuses_oversized_view() {
    let mut state = loaded();
    let mut changed = post(100);
    changed.liked = Some(true);
    assert!(state.update_post(changed));
    assert_eq!(state.cursor.max_id, 90);
    let mut large = post(100);
    large.raw = vec![0; MAX_RAW_BYTES + 1];
    assert!(!state.update_post(large));
    assert_eq!(state.posts[&100].liked, Some(true));
}

#[test]
fn update_post_evicts_oldest_when_at_capacity() {
    let mut state = State::default();
    for id in 1..=(MAX_POSTS as u64) {
        assert!(state.insert(post(id)));
    }
    assert_eq!(state.posts.len(), MAX_POSTS);
    assert!(state.update_post(post(MAX_POSTS as u64 + 1)));
    assert_eq!(state.posts.len(), MAX_POSTS);
    assert!(!state.posts.contains_key(&1));
    assert!(state.posts.contains_key(&(MAX_POSTS as u64 + 1)));
}

#[test]
fn intent_requires_current_account_snapshot_canonical_ids_and_single_attempt() {
    let mut state = loaded();
    let request = intent("comment");
    assert!(state.accepts(&request, "fixture_self"));
    assert!(!state.accepts(&request, "other_account"));
    for (field, value) in [
        ("account", "other_account"),
        ("version", "old"),
        ("post", "0100"),
        ("post", "0"),
        ("operation", "------------------------------------"),
        ("kind", "reply"),
    ] {
        let mut request = intent("comment");
        match field {
            "account" => request.account = value.into(),
            "version" => request.version = value.into(),
            "post" => request.post = value.into(),
            "operation" => request.operation = value.into(),
            _ => request.kind = value.into(),
        }
        assert!(!state.accepts(&request, "fixture_self"));
    }
    state.attempts.insert(request.operation.clone());
    assert!(!state.accepts(&request, "fixture_self"));
    let mut request = intent("like");
    request.content = "not empty".into();
    assert!(!state.accepts(&request, "fixture_self"));
    let mut request = intent("comment");
    request.content = "a".repeat(2001);
    assert!(!state.accepts(&request, "fixture_self"));
    assert!(serde_json::from_value::<Intent>(json!({"account":"fixture_self","operation":"00112233-4455-6677-8899-aabbccddeeff","post":"100","version":"a","kind":"delete_comment","comment":4294967297u64})).is_err());
}

#[test]
fn fresh_preflight_refuses_changed_like_state_and_non_owned_or_duplicate_comments() {
    let mut object = post(100);
    assert!(write_preflight(&intent("like"), &object, "fixture_self").is_ok());
    object.liked = None;
    assert!(write_preflight(&intent("like"), &object, "fixture_self").is_err());
    object.liked = Some(true);
    assert!(write_preflight(&intent("unlike"), &object, "fixture_self").is_ok());
    object.comments = vec![comment(-7, "fixture_self", "ordinary")];
    assert!(write_preflight(&intent("delete_comment"), &object, "fixture_self").is_ok());
    assert!(write_preflight(&intent("delete_comment"), &object, "other_account").is_err());
    object
        .comments
        .push(comment(-7, "fixture_self", "duplicate"));
    assert!(write_preflight(&intent("delete_comment"), &object, "fixture_self").is_err());
}

#[test]
fn reconciliation_does_not_mistake_old_same_text_or_partial_absence_for_success() {
    let mut before = post(100);
    before.comments = vec![comment(1, "fixture_self", "ordinary comment")];
    let mut after = before.clone();
    assert!(!reconciled(
        &intent("comment"),
        &before,
        &after,
        "fixture_self"
    ));
    after
        .comments
        .push(comment(2, "fixture_self", "ordinary comment"));
    assert!(reconciled(
        &intent("comment"),
        &before,
        &after,
        "fixture_self"
    ));
    after.comments[1].username = "other_user".into();
    assert!(!reconciled(
        &intent("comment"),
        &before,
        &after,
        "fixture_self"
    ));
    after.comments.clear();
    after.comment_count = Some(3);
    assert!(!reconciled(
        &intent("delete_comment"),
        &before,
        &after,
        "fixture_self"
    ));
    after.comment_count = Some(0);
    assert!(reconciled(
        &intent("delete_comment"),
        &before,
        &after,
        "fixture_self"
    ));
    after.publisher = "other_publisher".into();
    assert!(!reconciled(
        &intent("delete_comment"),
        &before,
        &after,
        "fixture_self"
    ));
}

#[test]
fn sequence_uses_old_process_counter_and_never_wraps() {
    let counter = AtomicU64::new(0);
    assert_eq!(next_sequence(&counter), Some(0));
    assert_eq!(next_sequence(&counter), Some(1));
    counter.store(u64::MAX - 1, Ordering::Relaxed);
    assert_eq!(next_sequence(&counter), Some(u64::MAX - 1));
    assert_eq!(next_sequence(&counter), None);
    assert_eq!(counter.load(Ordering::Relaxed), u64::MAX);
}

#[test]
fn retained_history_active_window_accepts_new_posts_after_filling_without_inventing_deletion() {
    let mut state = State::default();
    state
        .apply_page(ReadMode::Refresh, page(&(1..=500).collect::<Vec<_>>()))
        .unwrap();
    state.apply_page(ReadMode::Refresh, page(&[501])).unwrap();
    assert_eq!(state.posts.len(), 500);
    assert!(state.posts.contains_key(&501) && state.posts.contains_key(&2));
    assert!(!state.posts.contains_key(&1)); // Memory window only, not a server tombstone.
    assert_eq!(state.cursor.max_id, 501);
}

#[test]
fn refresh_window_gap_marks_remote_deleted_retains_content_and_remove_post_clears_it() {
    let mut state = State::default();
    state
        .apply_page(ReadMode::Refresh, page(&[110, 100, 90]))
        .unwrap();
    // Refresh sees 110 and 90, omitting 100 within [90..110] -> 100 marked remote_deleted.
    state
        .apply_page(ReadMode::Refresh, page(&[110, 90]))
        .unwrap();
    assert!(state.remote_deleted.contains(&100));
    assert!(state.posts.contains_key(&100));
    assert!(!state.accepts(&intent("like"), "fixture_self"));
    let view = state.view("fixture_self");
    let row_100 = view["posts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "100")
        .unwrap();
    assert_eq!(row_100["remote_deleted"], true);

    // remove_post clears it completely.
    state.remove_post(100);
    assert!(!state.posts.contains_key(&100));
    assert!(!state.remote_deleted.contains(&100));
}

#[test]
fn force_refresh_clears_md5_and_more_page_gap_marks_remote_deleted() {
    let mut state = State::default();
    state
        .apply_page(ReadMode::Refresh, page(&[110, 100, 90, 80, 70]))
        .unwrap();
    let force_cursor = state.request_cursor(ReadMode::ForceRefresh).unwrap();
    assert_eq!((force_cursor.max_id, force_cursor.filter_id), (0, 0));
    assert!(force_cursor.md5.is_empty());

    // ForceRefresh returns [110, 100] (max_id = 100, clears visited), then More returns [70] (skipping 90 & 80 inside [70..100]).
    state
        .apply_page(ReadMode::ForceRefresh, page(&[110, 100]))
        .unwrap();
    state.apply_page(ReadMode::More, page(&[70])).unwrap();
    assert!(state.remote_deleted.contains(&90));
    assert!(state.remote_deleted.contains(&80));
    assert!(!state.remote_deleted.contains(&110));
    assert!(!state.remote_deleted.contains(&70));
}

#[test]
fn post_owner_can_delete_other_users_comment_and_reply_validates_target() {
    let mut own_post = post(100);
    own_post.publisher = "fixture_self".into();
    own_post.comments = vec![comment(-7, "fixture_other", "他人评论")];
    let mut state = State::default();
    state.apply_page(ReadMode::Refresh, page(&[100])).unwrap();
    state.update_post(own_post.clone());

    let delete_other = Intent {
        account: "fixture_self".into(),
        operation: "11111111-1111-4111-8111-111111111111".into(),
        post: "100".into(),
        version: State::version(&own_post),
        kind: "delete_comment".into(),
        content: String::new(),
        comment: Some(-7),
        reply_comment_id: None,
        reply_username: None,
    };
    assert!(state.accepts(&delete_other, "fixture_self"));
    assert!(write_preflight(&delete_other, &own_post, "fixture_self").is_ok());

    let mut reply_ok = Intent {
        account: "fixture_self".into(),
        operation: "22222222-2222-4222-8222-222222222222".into(),
        post: "100".into(),
        version: State::version(&own_post),
        kind: "comment".into(),
        content: "回复你".into(),
        comment: None,
        reply_comment_id: Some(-7),
        reply_username: Some("fixture_other".into()),
    };
    assert!(state.accepts(&reply_ok, "fixture_self"));
    assert!(write_preflight(&reply_ok, &own_post, "fixture_self").is_ok());

    reply_ok.reply_comment_id = Some(-99);
    assert_eq!(
        write_preflight(&reply_ok, &own_post, "fixture_self"),
        Err("reply_target_missing")
    );
}

#[test]
fn user_page_deletion_check_marks_missing_posts_only_when_not_restricted() {
    use wechat_ext_moments::{MomentsUserPage, UserPageCursor};
    let mut state = State::default();
    let mut user_post_old = post(50);
    user_post_old.publisher = "friend_a".into();
    let mut user_post_new = post(100);
    user_post_new.publisher = "friend_a".into();
    state.put_user_post(user_post_old.clone());
    state.insert(user_post_new.clone());

    assert!(state.mark_remote_deleted(50));
    state.remote_deleted.remove(&50);

    let restricted = MomentsUserPage {
        posts: vec![],
        cursor: UserPageCursor::default(),
        total_count: None,
        ret_tips: None,
        continue_id: None,
        unchanged: false,
        reached_end: true,
        visibility_restricted: true,
    };
    assert!(!state.apply_user_page_deletion_check("friend_a", 0, &restricted, "fixture_self"));
    assert!(!state.remote_deleted.contains(&50));
    assert!(!state.remote_deleted.contains(&100));

    let unrestricted = MomentsUserPage {
        posts: vec![user_post_new],
        cursor: UserPageCursor::default(),
        total_count: Some(1),
        ret_tips: None,
        continue_id: None,
        unchanged: false,
        reached_end: true,
        visibility_restricted: false,
    };
    let _ = state.apply_user_page_deletion_check("friend_a", 0, &unrestricted, "fixture_self");
    assert!(state.remote_deleted.contains(&50));
    assert!(!state.remote_deleted.contains(&100));
    assert_eq!(
        state.user_deleted_views("friend_a", "fixture_self").len(),
        1
    );
}

#[test]
fn accepts_publish_validates_share_card_payload() {
    let state = State::default();
    let valid: PublishIntent = serde_json::from_value(serde_json::json!({
        "account": "fixture_self",
        "operation": "11111111-1111-4111-8111-111111111111",
        "clientId": "0123456789abcdef0123456789abcdef",
        "visibility": "only_me",
        "mediaKind": "share_card",
        "shareCard": {
            "kind": "link",
            "title": "Example",
            "url": "https://example.com"
        }
    }))
    .unwrap();
    assert!(state.accepts_publish(&valid, 0, "fixture_self").is_ok());
    assert_eq!(
        state.accepts_publish(&valid, 1, "fixture_self"),
        Err("invalid_media_payload")
    );

    let missing_card: PublishIntent = serde_json::from_value(serde_json::json!({
        "account": "fixture_self",
        "operation": "11111111-1111-4111-8111-111111111111",
        "clientId": "0123456789abcdef0123456789abcdef",
        "visibility": "only_me",
        "mediaKind": "share_card"
    }))
    .unwrap();
    assert_eq!(
        state.accepts_publish(&missing_card, 0, "fixture_self"),
        Err("invalid_share_card")
    );
}
