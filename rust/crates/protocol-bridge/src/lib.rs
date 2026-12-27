//! Decode sync pages in-process using the upstream protocol. Packet sources own
//! transport authentication; decoding alone does not authenticate a response.
#![allow(
    dead_code,
    clippy::too_many_arguments,
    clippy::missing_safety_doc,
    clippy::large_enum_variant,
    clippy::type_complexity,
    clippy::items_after_test_module,
    clippy::never_loop,
    clippy::collapsible_if,
    clippy::manual_inspect,
    clippy::double_ended_iterator_last,
    clippy::clone_on_ref_ptr,
    clippy::needless_return,
    clippy::nonminimal_bool
)]

use serde_json::{json, Value};
use wechat_protocol::{protobuf as p, wire};

use base64::{engine::general_purpose::STANDARD, Engine};
mod attachment_sink;
mod attachments;
mod avatars;
pub mod call_audio;
mod call_notifications;
mod call_signaling;
mod call_video;
mod call_voice;
mod channels_playback;
mod chat_migration;
mod combine_send;
mod contact_changes;
mod contact_guard;
mod contact_privacy;
mod contact_remark;
mod contact_removal;
mod contact_sort;
mod directory;
mod file_send;
mod file_send_reuse;
mod foreground_push;
mod forward_app;
mod forward_card;
mod forward_contact;
mod forward_media;
mod forward_record;
mod forwarded_card;
mod friend_inbox;
mod friends;
mod group_creation;
mod group_management;
mod guarded_client;
mod message_projection;
mod miniprogram_card;
mod mobile_features;
mod moments;
mod moments_media;
pub mod native_session;
pub mod native_transport;
mod pack_archive;
mod pictures;
mod read_sync;
mod session_ffi;
mod session_vault;
mod sticker_library;
mod sticker_maker;
mod stickers;
pub mod text_send;
mod thread_preferences;
mod typing;
mod videos;
mod voices;

/// Invoke the opt-in network diagnostic on a work thread. It opens only a
/// temporary loopback connection and does not call the account service.
#[no_mangle]
pub extern "C" fn xm_loopback_check() -> u8 {
    u8::from(native_transport::loopback_check())
}

const DEMO_ACCOUNT: &str = "demo_self";
const MAX_PACKET: usize = 256 * 1024;
const MAX_CURSOR: usize = 4096;
const MAX_ACCOUNT: usize = 512;
// Deferred repair is a separate, smaller ABI. A live server page is atomic:
// never truncate commands to fit the repair window.
const MAX_REPAIR_COMMANDS: usize = 256;
const MAX_SYNC_COMMANDS: usize = 1024;
const LARGE_PAGE_BYTES: usize = 2 * 1024 * 1024;

fn fixture_message(from: &str, to: &str, body: &str, id: u64, timestamp: u32) -> Vec<u8> {
    fixture_message_kind(from, to, body, id, timestamp, 1)
}

fn fixture_message_kind(
    from: &str,
    to: &str,
    body: &str,
    id: u64,
    timestamp: u32,
    kind: u64,
) -> Vec<u8> {
    fixture_message_with_inline(from, to, body, id, timestamp, kind, &[])
}

fn fixture_message_with_inline(
    from: &str,
    to: &str,
    body: &str,
    id: u64,
    timestamp: u32,
    kind: u64,
    inline: &[u8],
) -> Vec<u8> {
    [
        p::uint(1, 1),
        p::bytes(2, &p::bytes(1, from.as_bytes())),
        p::bytes(3, &p::bytes(1, to.as_bytes())),
        p::uint(4, kind),
        p::bytes(5, &p::bytes(1, body.as_bytes())),
        p::uint(6, 0),
        p::uint(7, 0),
        p::bytes(8, &p::buffer(inline)),
        p::uint(9, timestamp.into()),
        p::uint(12, id),
    ]
    .concat()
}

const DEMO_FILE: &str = "小而美 · 示例附件\n这是本机演示文件，没有连接微信。\n";

fn fixture_packet(prior: &[u8]) -> Option<Vec<u8>> {
    let mark = if prior.is_empty() {
        0
    } else {
        let keys = wire::decode_cursor(prior).ok()?;
        match keys.as_slice() {
            [(1, mark @ 1..=10)] => *mark,
            _ => return None,
        }
    };
    let incoming = |from, body, id, time| (5, fixture_message(from, DEMO_ACCOUNT, body, id, time));
    let outgoing = |to, body, id, time| (5, fixture_message(DEMO_ACCOUNT, to, body, id, time));
    let replay = || incoming("demo_lin", "我把集合地点发在这里了。", 1007, 1_795_656_000);
    let rich = || {
        vec![
        (5, fixture_message_kind(
            DEMO_ACCOUNT, "demo_lin",
            "<msg><appmsg><title>我会提前到。</title><type>57</type><refermsg><type>1</type><svrid>1007</svrid><fromusr>demo_lin</fromusr><content>不使用此内嵌预览</content></refermsg></appmsg></msg>",
            1010, 1_795_656_450, 49,
        )),
        (5, fixture_message_kind(
            DEMO_ACCOUNT, "demo_notes",
            "<sysmsg type='revokemsg'><revokemsg><session>demo_notes</session><newmsgid>1006</newmsgid></revokemsg></sysmsg>",
            1011, 1_795_656_550, 10002,
        )),
    ]
    };
    let picture = || {
        (5, fixture_message_kind(
        DEMO_ACCOUNT, "demo_notes",
        "<msg><img cdnmidimgurl='synthetic-picture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>",
        1012, 1_795_656_600, 3,
    ))
    };
    let file = || {
        let xml = format!("<msg><appmsg><title>小而美示例.txt</title><type>6</type><md5>3c6c1a9e230e7856990faff173b10f59</md5><appattach><totallen>{}</totallen><cdnattachurl>synthetic-file</cdnattachurl><aeskey>000102030405060708090a0b0c0d0e0f</aeskey></appattach></appmsg></msg>", DEMO_FILE.len());
        (
            5,
            fixture_message_kind(DEMO_ACCOUNT, "demo_notes", &xml, 1013, 1_795_656_700, 49),
        )
    };
    let video = || {
        let xml = format!("<msg><videomsg playlength='1' cdnvideourl='synthetic-video' length='{}' md5='519b55b74820ac6cbb2b1ad3d0cf10e5' aeskey='01010101010101010101010101010101'/></msg>", videos::DEMO_CLIP.len());
        (
            5,
            fixture_message_kind(DEMO_ACCOUNT, "demo_notes", &xml, 1014, 1_795_656_800, 43),
        )
    };
    let voice = || {
        let xml = format!(
            "<msg><voicemsg voiceformat='4' endflag='1' length='{}' voicelength='{}'/></msg>",
            voices::demo_silk().map_or(0, <[u8]>::len),
            voices::DEMO_DURATION
        );
        (
            5,
            fixture_message_kind(DEMO_ACCOUNT, "demo_notes", &xml, 1015, 1_795_656_900, 34),
        )
    };
    let sticker = || {
        let bytes = stickers::builtin(0).unwrap_or_default();
        let xml = format!("<msg><emoji md5='{}' len='{}' cdnurl='https://wxapp.tc.qq.com/local-demo-sticker'/></msg>",
                          stickers::digest(bytes), bytes.len());
        (
            5,
            fixture_message_kind(DEMO_ACCOUNT, "demo_notes", &xml, 1016, 1_795_657_000, 47),
        )
    };
    let static_cards = || {
        [
        (5, fixture_message_kind(
            DEMO_ACCOUNT, "demo_notes",
            "<msg username='demo_painter' nickname='林小画'/>",
            1017, 1_795_657_060, 42,
        )),
        (5, fixture_message_kind(
            DEMO_ACCOUNT, "demo_notes",
            "<msg><location x='35.0' y='118.0' label='示例地点 · 不用于导航' poiname='周末展览集合点'/></msg>",
            1018, 1_795_657_120, 48,
        )),
    ]
    };
    let (next, flags, commands) = match mark {
        0 => (
            1,
            0,
            vec![
                incoming("demo_lin", "周末去看展吗？新展刚开。", 1001, 1_795_654_800),
                outgoing("demo_lin", "好呀，我看看时间。", 1002, 1_795_654_920),
                incoming("demo_lin", "周六下午两点，门口见。", 1003, 1_795_655_160),
                incoming(
                    "demo_book@chatroom",
                    "下次聚会的书单已经整理好了。",
                    1004,
                    1_795_651_200,
                ),
                incoming("demo_yu", "照片收到啦，谢谢！", 1005, 1_795_565_400),
                outgoing("demo_notes", "待办：整理这周的笔记。", 1006, 1_795_479_000),
            ],
        ),
        1 => (2, 1, vec![replay()]),
        2 => (
            10,
            0,
            vec![
                replay(),
                incoming(
                    "demo_book@chatroom",
                    "周日下午三点，老地方见。",
                    1007,
                    1_795_656_300,
                ),
                (4096, b"synthetic unhandled command".to_vec()),
            ]
            .into_iter()
            .chain(rich())
            .chain([picture(), file(), video(), voice(), sticker()])
            .chain(static_cards())
            .collect(),
        ),
        3 => (
            9,
            0,
            rich()
                .into_iter()
                .chain([picture(), file(), video(), voice(), sticker()])
                .collect(),
        ),
        4 => (9, 0, vec![picture(), file(), video(), voice(), sticker()]),
        5 => (9, 0, vec![file(), video(), voice(), sticker()]),
        6 => (9, 0, vec![video(), voice(), sticker()]),
        7 => (9, 0, vec![voice(), sticker()]),
        8 => (9, 0, vec![sticker()]),
        9 => (10, 0, static_cards().into()),
        _ => (10, 0, vec![]),
    };
    pack_sync(&commands, next, flags)
}

fn pack_sync(commands: &[(u64, Vec<u8>)], next: u64, flags: u64) -> Option<Vec<u8>> {
    let mut list = vec![p::uint(1, commands.len() as u64)];
    for (kind, payload) in commands {
        list.push(p::bytes(
            2,
            &p::message(&[p::uint(1, *kind), p::bytes(2, &p::buffer(payload))]).ok()?,
        ));
    }
    let cursor = p::message(&[
        p::uint(1, 1),
        p::bytes(2, &p::message(&[p::uint(1, 1), p::uint(2, next)]).ok()?),
    ])
    .ok()?;
    p::message(&[
        p::uint(1, 0),
        p::bytes(2, &p::message(&list).ok()?),
        p::uint(3, flags),
        p::bytes(4, &p::buffer(&cursor)),
    ])
    .ok()
}

fn decode_page(packet: &[u8], prior: &[u8], account: &str) -> Option<Vec<u8>> {
    if packet.is_empty()
        || packet.len() > MAX_PACKET
        || prior.len() > MAX_CURSOR
        || account.is_empty()
        || account.len() > MAX_ACCOUNT
    {
        return None;
    }
    if !prior.is_empty() {
        wire::decode_cursor(prior).ok()?;
    }
    project_batch(wire::decode_sync(packet, prior).ok()?, account)
}

fn project_batch(batch: wire::SyncBatch, account: &str) -> Option<Vec<u8>> {
    project_batch_with_calls(batch, account, |_| Vec::new()).ok()
}

fn project_batch_with_calls(
    batch: wire::SyncBatch,
    account: &str,
    call_events: impl FnOnce(&wire::SyncBatch) -> Vec<call_notifications::Event>,
) -> Result<Vec<u8>, &'static str> {
    if batch.commands.len() > MAX_SYNC_COMMANDS {
        return Err("sync_count");
    }
    if batch.cursor.len() > MAX_CURSOR {
        return Err("sync_cursor_size");
    }
    if batch.commands.len() > MAX_REPAIR_COMMANDS
        && batch.commands.iter().map(|cmd| cmd.payload.len()).sum::<usize>() > LARGE_PAGE_BYTES
    {
        return Err("sync_size");
    }
    let call_events = call_events(&batch);
    let moments_pending = batch.requests_moments_sync();
    let open_im_pending = batch.flags & wechat_protocol::openim::OPENIM_SELECTOR != 0;
    // Retain the identity of the authenticated page and the original command
    // ordinals. Aggregated sets alone cannot identify a replay after a rejoin.
    let directory_digest = if batch
        .commands
        .iter()
        .any(|cmd| matches!(sync_kind(cmd.id), SyncKind::Removal | SyncKind::Contact))
    {
        Some(contact_changes::batch_digest(&batch).ok_or("sync_encode")?)
    } else {
        None
    };
    let (
        messages,
        recalls,
        deferred,
        quote_blocked,
        friend_requests,
        contact_removals,
        group_departures,
        moment_read,
        moment_feed_read,
        read_cutoffs,
        contact_hints,
        sticker_library_changed,
        payment_updates,
        read_controls,
        recall_offsets,
        migration_events,
        own_profile_updates,
        security_checks,
    ) = project_commands(batch.commands, account)?;
    serde_json::to_vec(&json!({
        "cursor": batch.cursor, "hasMore": batch.continuation,
        "momentsPending": moments_pending, "openIMSyncPending": open_im_pending,
        "messages": messages, "recalls": recalls, "recallOffsets": recall_offsets,
        "deferred": deferred, "quoteBlockedThreads": quote_blocked,
        "friendRequests":friend_requests, "contactRemovals":contact_removals, "readCutoffs":read_cutoffs,
        "groupDepartures":group_departures,"momentNoticesRead": moment_read,
        "momentFeedRead": moment_feed_read,
        "directoryDigest":directory_digest, "directoryEvents":contact_hints.directory_events,
        "callEvents":call_events, "migrationEvents":migration_events,
        "ownProfileUpdates":own_profile_updates,
        "securityChecks":security_checks,
        "rosterVersions":contact_hints.rosters,
        "announcementVersions":contact_hints.announcements, "contactHints":contact_hints.peers,
        "pinUpdates":contact_hints.pin_updates, "muteUpdates":contact_hints.mute_updates,
        "groupSavedUpdates":contact_hints.group_saved_updates,
        "stickerLibraryChanged":sticker_library_changed,
        "paymentUpdates":payment_updates, "readControls":read_controls
    }))
    .map_err(|_| "sync_encode")
}

/// Native NewSync dispatch. Keep raw, unprojected commands, including
/// the explicit ignore (23); it is not a message or an unknown opcode.
#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum SyncKind {
    Unknown = 0,
    Account = 1,
    Contact = 2,
    Removal = 4,
    Message = 5,
    Ignored = 23,
    AccountImage = 35,
    AccountExtra = 44,
}

fn sync_kind(id: i32) -> SyncKind {
    match id {
        1 => SyncKind::Account,
        2 | 17 => SyncKind::Contact,
        4 | 7 | 16 => SyncKind::Removal,
        5 => SyncKind::Message,
        23 => SyncKind::Ignored,
        35 => SyncKind::AccountImage,
        44 => SyncKind::AccountExtra,
        _ => SyncKind::Unknown,
    }
}

#[no_mangle]
pub extern "C" fn xm_sync_command_family(id: i32) -> u8 {
    sync_kind(id) as u8
}

type ProjectedCommands = (
    Vec<Value>,
    Vec<Value>,
    Vec<Value>,
    std::collections::BTreeSet<String>,
    Vec<Value>,
    std::collections::BTreeSet<String>,
    std::collections::BTreeSet<String>,
    Option<u32>,
    Option<u32>,
    std::collections::BTreeMap<String, u32>,
    contact_changes::Hints,
    bool,
    Vec<Value>,
    Vec<Value>,
    Vec<usize>,
    Vec<Value>,
    Vec<Value>,
    Vec<Value>,
);

// Only an omitted default on a structurally intact ordinary inbound message
// may be quarantined. Validate using the pinned decoder; never display or
// persist a synthesized message. Corrupt buffers, controls and foreign rows fail closed.
fn check_deferred_add(payload: &[u8], account: &str) -> Result<(), &'static str> {
    if payload.len() > 512 * 1024 {
        return Err("sync_size");
    }
    let fields = p::decode(payload).map_err(|_| "sync_add")?;
    // Upstream also rejects a foreign direct message before returning AddMessage.
    // Classify it separately so it cannot trigger a transport recovery.
    let party = |number| {
        let nested = p::decode(p::data(&fields, number).ok()?).ok()?;
        let id = p::data(&nested, 1).ok()?;
        (!id.is_empty()).then_some(id == account.as_bytes())
    };
    if party(2) == Some(false) && party(3) == Some(false) {
        return Err("sync_recipient");
    }
    let mut check = payload.to_vec();
    for number in [6, 7] {
        if p::optional(&fields, number).map_err(|_| "sync_add")?.is_none() {
            check.extend(p::uint(number, 0));
        }
    }
    if p::optional(&fields, 8).map_err(|_| "sync_add")?.is_none() {
        check.extend(p::bytes(8, &p::buffer(&[])));
    }
    if check.len() == payload.len() {
        return Err("sync_add");
    }
    let msg = wire::decode_add_message(&check, account).map_err(|_| "sync_add")?;
    (msg.to == account
        && msg.from != account
        && matches!(msg.message_type, 1 | 3 | 34 | 43 | 47)
        && msg.server_message_id.is_some()
        && msg.created_at > 0
        && !msg.content.is_empty())
    .then_some(())
    .ok_or("sync_add")
}

pub(crate) fn project_commands(
    commands: Vec<wire::SyncCommand>,
    account: &str,
) -> Result<ProjectedCommands, &'static str> {
    let mut messages = Vec::new();
    let mut recalls = Vec::new();
    // Ordinal between projected messages, not the index in the filtered
    // recall list. A file can replace an upload notice within this batch.
    let mut recall_offsets = Vec::new();
    let mut deferred = Vec::new();
    let mut quote_blocked = std::collections::BTreeSet::new();
    let mut friend_requests = Vec::new();
    let mut contact_removals = std::collections::BTreeSet::new();
    let mut group_departures = std::collections::BTreeSet::new();
    let mut moment_read: Option<u32> = None;
    let mut moment_feed_read: Option<u32> = None;
    let mut read_controls = Vec::new();
    let mut read_cutoffs = std::collections::BTreeMap::<String, u32>::new();
    let mut contact_hints = contact_changes::Hints::default();
    let mut sticker_library_changed = false;
    let mut payment_updates = Vec::new();
    let mut migration_events = Vec::new();
    let mut own_profile_updates = Vec::new();
    let mut security_checks = Vec::new();
    for (position, command) in commands.into_iter().enumerate() {
        let family = sync_kind(command.id);
        match family {
            SyncKind::Account => {
                if let Ok(sync) = wechat_protocol::own_profile::decode_mod_user_info_sync(&command.payload) {
                    if sync.username.is_empty() || sync.username == account {
                        let card = sync.person_card.as_ref();
                        own_profile_updates.push(json!({
                            "kind": "modUserInfo",
                            "nickname": sync.nickname,
                            "alias": sync.alias,
                            "sex": card.map(|c| c.gender.as_wire()),
                            "signature": card.map(|c| c.signature.clone()),
                            "country": card.map(|c| c.country.clone()),
                            "province": card.map(|c| c.province.clone()),
                            "city": card.map(|c| c.city.clone()),
                        }));
                    }
                }
            }
            SyncKind::AccountImage => {
                if let Ok(sync) = wechat_protocol::own_profile::decode_mod_user_img_sync(&command.payload) {
                    if !sync.big_head_img_url.is_empty() || !sync.small_head_img_url.is_empty() {
                        own_profile_updates.push(json!({
                            "kind": "modUserImg",
                            "bigHeadImgUrl": (!sync.big_head_img_url.is_empty()).then_some(sync.big_head_img_url),
                            "smallHeadImgUrl": (!sync.small_head_img_url.is_empty()).then_some(sync.small_head_img_url),
                        }));
                    }
                }
            }
            SyncKind::AccountExtra => {
                if let Ok(sync) = wechat_protocol::own_profile::decode_user_info_ext_sync(&command.payload) {
                    own_profile_updates.push(json!({
                        "kind": "userInfoExt",
                        "bigHeadImgUrl": sync.big_head_img_url,
                        "smallHeadImgUrl": sync.small_head_img_url,
                        "patSuffix": sync.pat_suffix,
                        "momentsCoverUrl": sync.moments.as_ref().and_then(|m| m.sns_bg_img_id.clone()),
                        "momentsCoverId": sync.moments.as_ref().and_then(|m| m.sns_bg_object_id.map(|id| id.to_string())),
                    }));
                }
            }
            _ => {}
        }
        if family == SyncKind::Contact {
            // Only queue an exact lookup. A sparse contact is never proof of
            // membership, permission or a rename. Preserve its original bytes.
            if let Some(peer) = contact_hints.observe(&command.payload, account) {
                contact_hints
                    .directory_events
                    .push(json!({"position":position,"kind":"lookup","peer":peer}));
            }
        }
        if family == SyncKind::Removal {
            if let Some(peer) = contact_removal::event(&command.payload, account) {
                contact_hints.clear_peer_flags(&peer);
                let room = group_management::valid_room(&peer);
                let kind = if room { "depart" } else { "remove" };
                contact_hints
                    .directory_events
                    .push(json!({"position":position,"kind":kind,"peer":peer}));
                if room {
                    group_departures.insert(peer);
                } else {
                    contact_removals.insert(peer);
                }
                continue;
            }
        }
        if family == SyncKind::Message {
            let msg = match wire::decode_add_message(&command.payload, account) {
                Ok(msg) => msg,
                Err(_) => {
                    check_deferred_add(&command.payload, account)?;
                    deferred.push(json!({"kind":command.id, "payload":command.payload}));
                    continue;
                }
            };
            if msg.from != account && msg.to != account {
                return Err("sync_recipient");
            }
            if let Some((thread_id, body, notice_type, opt_update)) =
                message_projection::payment_system_notice(&msg, account)
            {
                if let Some(id) = msg.server_message_id.as_deref() {
                    messages.push(json!({
                        "id": id, "threadID": thread_id, "body": body,
                        "outgoing": false, "timestamp": msg.created_at,
                        "systemNoticeType": notice_type, "countsAsUnread": false
                    }));
                    if let Some(update) = opt_update {
                        if payment_updates.len() < 256 {
                            payment_updates.push(update);
                        }
                    }
                    continue;
                }
            }
            if let Some(update) = message_projection::payment_update(&msg, account) {
                if payment_updates.len() < 256 {
                    payment_updates.push(update);
                } else {
                    deferred.push(json!({"kind":command.id, "payload":command.payload}));
                }
                continue;
            }
            if sticker_library::supported_sticker_control(&msg, account) {
                sticker_library_changed = true;
                deferred.push(json!({"kind":command.id, "payload":command.payload}));
                continue;
            }
            if let Some(read) =
                wechat_protocol::read_control::parse_remote_moment_notices_read(&msg, account)
            {
                // Zero is the explicit clear-all marker, not a missing notification.
                read_controls.push(json!({"receipt":read_sync::receipt(&command.payload),
                    "op":7,"time":read.up_to.unwrap_or(0)}));
                moment_read = Some(match (moment_read, read.up_to) {
                    (Some(0), _) | (_, None) => 0,
                    (prior, Some(up_to)) => prior.unwrap_or_default().max(up_to),
                });
                continue;
            }
            if let Some(read) =
                wechat_protocol::read_control::parse_remote_moment_feed_read(&msg, account)
            {
                read_controls.push(json!({"receipt":read_sync::receipt(&command.payload),
                    "op":9,"time":read.up_to}));
                moment_feed_read = Some(moment_feed_read.unwrap_or_default().max(read.up_to));
                continue;
            }
            if let Some(ev) =
                wechat_ext_compat::status_notify_ext::parse_mobile_migration_notify(&msg, account)
            {
                if migration_events.len() < 16 {
                    if let Ok(val) = serde_json::to_value(ev) {
                        migration_events.push(val);
                    }
                }
                continue;
            }
            if let Some(control) = read_sync::remote(&msg, account) {
                read_controls.push(control.control(&command.payload));
                if control.clears() {
                    let cutoff = read_cutoffs.entry(control.thread.clone()).or_default();
                    *cutoff = (*cutoff).max(control.time);
                }
                if control.incomplete() {
                    deferred.push(json!({"kind":command.id, "payload":command.payload}));
                }
                continue;
            }
            if let Some(friend) = friend_inbox::project(&msg, account) {
                friend_requests.push(friend);
                continue;
            }
            if let Some(recall) = message_projection::recall(&msg, account) {
                recall_offsets.push(messages.len());
                recalls.push(json!({"threadID":msg.peer, "serverOrLocalID":recall}));
                continue;
            }
            if let Some(sec) = message_projection::security_check_notice(&msg, account) {
                if security_checks.len() < 256 {
                    security_checks.push(sec);
                }
                continue;
            }
            if let Some(body) = message_projection::template_system_notice(&msg, account) {
                if let Some(id) = msg.server_message_id.as_deref() {
                    messages.push(json!({
                        "id": id,
                        "threadID": msg.peer,
                        "body": body,
                        "outgoing": false,
                        "timestamp": msg.created_at,
                        "systemNoticeType": 10000,
                        "countsAsUnread": false
                    }));
                    continue;
                }
            }
            if let Some((notice_type, body, pat)) = message_projection::pat_notice(&msg, account) {
                if let Some(id) = msg.server_message_id.as_deref() {
                    let is_outgoing = pat["fromUser"].as_str() == Some(account);
                    messages.push(json!({
                        "id": id,
                        "threadID": msg.peer,
                        "body": body,
                        "outgoing": is_outgoing,
                        "timestamp": msg.created_at,
                        "systemNoticeType": notice_type,
                        "patNotice": pat,
                        "countsAsUnread": false,
                        "recallWindowSeconds": 120,
                    }));
                    continue;
                }
            }
            if message_projection::possible_recall(&msg) {
                quote_blocked.insert(msg.peer.clone());
            }
            if matches!(msg.message_type, 10000 | 11000) {
                if let Some((id, body)) = msg
                    .server_message_id
                    .as_deref()
                    .zip(message_projection::plain_system_notice(&msg, account))
                {
                    messages.push(json!({
                        "id":id, "threadID":msg.peer, "body":body, "outgoing":false,
                        "timestamp":msg.created_at, "systemNoticeType":msg.message_type
                    }));
                } else if let Some((thread_id, body, notice_type, opt_update)) =
                    msg.server_message_id
                        .as_deref()
                        .and_then(|_| message_projection::payment_system_notice(&msg, account))
                {
                    let id = msg.server_message_id.as_deref().unwrap();
                    messages.push(json!({
                        "id": id, "threadID": thread_id, "body": body,
                        "outgoing": false, "timestamp": msg.created_at,
                        "systemNoticeType": notice_type, "countsAsUnread": false
                    }));
                    if let Some(update) = opt_update {
                        if payment_updates.len() < 256 {
                            payment_updates.push(update);
                        }
                    }
                } else {
                    deferred.push(json!({"kind":command.id, "payload":command.payload}));
                }
                continue;
            }
            if msg.message_type == 50 {
                if let Some((id, record)) = msg
                    .server_message_id
                    .as_deref()
                    .zip(message_projection::call_history(&msg, account))
                {
                    messages.push(json!({
                        "id":id, "threadID":msg.peer, "body":"语音/视频通话", "outgoing":msg.outgoing,
                        "timestamp":record.timestamp, "groupSenderID":message_projection::group_sender(&msg, account),
                        "countsAsUnread":record.unread, "callHistory":record.display
                    }));
                } else {
                    deferred.push(json!({"kind":command.id,"payload":command.payload}));
                }
                continue;
            }
            let quote = message_projection::quote(&msg, account);
            let mentions = message_projection::mention_ids(&msg);
            let group_sender = message_projection::group_sender(&msg, account).map(str::to_owned);
            // Reuse the validated source metadata regardless of how the
            // body is projected, including unsupported media placeholders.
            let mut emit = |mut row: Value| {
                // Persist positive permission from the actual message, not its display label.
                let is_notice_card = row
                    .get("attachedLink")
                    .and_then(|v| v.get("kind"))
                    .and_then(|v| v.as_str())
                    == Some("notice");
                if msg.message_type == 49
                    && !is_notice_card
                    && (row.get("attachedLink").is_some()
                        || row.get("quoteServerID").is_some()
                        || row.get("attachedForward").is_some())
                {
                    let permitted =
                        message_projection::permitted_app_type(&msg, account).unwrap_or(0);
                    row["forwardAppType"] = json!(permitted);
                    if permitted != 57 {
                        row.as_object_mut()
                            .and_then(|object| object.remove("forwardQuote"));
                    }
                }
                if let Some(ids) = &mentions {
                    row["mentionIDs"] = json!(ids);
                }
                // A replay of a previously public fallback may now be restricted.
                // Persist a negative decision even when the display reverts to a placeholder.
                if row["applicationMessage"]["subtype"]
                    .as_u64()
                    .and_then(|n| u32::try_from(n).ok())
                    .is_some_and(forward_app::public_fallback)
                {
                    row["forwardAppType"] =
                        json!(if row["applicationMessage"]["placeholder"] == false {
                            message_projection::permitted_app_type(&msg, account).unwrap_or(0)
                        } else {
                            0
                        });
                }
                if msg.message_type == 49
                    && !is_notice_card
                    && (row.get("attachedLink").is_some()
                        || row
                            .get("applicationMessage")
                            .is_some_and(|v| v["placeholder"] == false))
                {
                    if row["applicationMessage"]["subtype"]
                        .as_u64()
                        .is_some_and(|k| matches!(k, 1 | 24 | 33 | 36 | 63 | 87))
                    {
                        row["forwardAppType"] = json!(message_projection::permitted_app_type(
                            &msg, account
                        )
                        .unwrap_or(0));
                    }
                    if let Some(card) = forward_app::project_message(&msg, account) {
                        row["forwardAppType"] = json!(card.kind);
                        row["forwardRich"] = json!(card);
                    }
                }
                messages.push(row);
            };
            if let Some(id) = msg.server_message_id.as_deref() {
                if let Some(quote) = quote {
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":quote.body, "quoteServerID":quote.target,
                        "outgoing":msg.outgoing, "timestamp":msg.created_at,
                        "groupSenderID":group_sender
                    });
                    if let Some(info) = quote.forward_ref {
                        row["forwardQuote"] = info;
                    }
                    if let Some(excerpt) = quote.excerpt {
                        row["embeddedQuote"] = excerpt;
                    }
                    emit(row);
                    continue;
                }
                if let Some(card) = forwarded_card::project(&msg, account) {
                    emit(json!({
                        "id":id, "threadID":msg.peer, "body":"合并转发", "outgoing":msg.outgoing,
                        "timestamp":msg.created_at, "groupSenderID":group_sender, "attachedForward":card
                    }));
                    continue;
                }
                if let Some((summary, due)) = message_projection::due_reminder_card(&msg, account) {
                    emit(json!({
                        "id": id,
                        "threadID": msg.peer,
                        "body": summary,
                        "outgoing": msg.outgoing,
                        "timestamp": msg.created_at,
                        "groupSenderID": group_sender,
                        "dueReminder": due
                    }));
                    continue;
                }
                if let Some(card) = message_projection::service_push_card(&msg, account) {
                    emit(json!({
                        "id":id, "threadID":msg.peer, "body":"链接卡片", "outgoing":msg.outgoing,
                        "timestamp":msg.created_at, "groupSenderID":group_sender, "attachedLink":card
                    }));
                    continue;
                }
                if let Some(card) = message_projection::link_card(&msg, account) {
                    let unsupported =
                        card["kind"] == "channels" && card["channelsPacket"].is_null();
                    emit(json!({
                        "id":id, "threadID":msg.peer, "body":"链接卡片", "outgoing":msg.outgoing,
                        "timestamp":msg.created_at, "groupSenderID":group_sender, "attachedLink":card
                    }));
                    if unsupported {
                        // Keep source evidence for unsupported Channels formats.
                        deferred.push(json!({"kind":command.id,"payload":command.payload}));
                    }
                    continue;
                }
                if let Some((body, field, card)) = message_projection::static_card(&msg, account) {
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":body, "outgoing":msg.outgoing,
                        "timestamp":msg.created_at, "groupSenderID":group_sender
                    });
                    row[field] = card;
                    emit(row);
                    continue;
                }
                if let Some((sticker, supported)) = stickers::project_shared(&msg, account) {
                    emit(json!({
                        "id":id, "threadID":msg.peer, "body":"表情",
                        "outgoing":msg.outgoing, "timestamp":msg.created_at,
                        "groupSenderID":group_sender, "attachedSticker":sticker
                    }));
                    if !supported {
                        deferred.push(json!({"kind":command.id, "payload":command.payload}));
                    }
                    continue;
                }
                if let Some((body, note)) = message_projection::group_note(&msg, account) {
                    emit(json!({
                        "id": id, "threadID": msg.peer, "body": body,
                        "outgoing": msg.outgoing, "timestamp": msg.created_at,
                        "groupSenderID": group_sender, "attachedGroupNote": note
                    }));
                    continue;
                }
                if let Some((file, supported)) = attachments::project(&msg, account) {
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":"文件",
                        "outgoing":msg.outgoing, "timestamp":msg.created_at,
                        "groupSenderID":group_sender, "attachedFile":file
                    });
                    if let Some(oid) = attachments::overwrite_new_msg_id(&msg, account) {
                        row["overwriteNewMsgId"] = json!(oid);
                    }
                    emit(row);
                    if !supported {
                        deferred.push(json!({"kind":command.id, "payload":command.payload}));
                    }
                    continue;
                }
                if let Some(file) = attachments::project_upload_notice(&msg, account) {
                    emit(json!({
                        "id": id, "threadID": msg.peer, "body": "文件",
                        "outgoing": msg.outgoing, "timestamp": msg.created_at,
                        "groupSenderID": group_sender, "attachedFile": file
                    }));
                    continue;
                }
                if msg.message_type == 47 {
                    let (sticker, supported) = stickers::project(&msg, account);
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":"表情", "outgoing":msg.outgoing,
                        "timestamp":msg.created_at, "groupSenderID":group_sender, "attachedSticker":sticker
                    });
                    if let Some(target_id) =
                        message_projection::media_quote_server_id(&msg, account)
                    {
                        row["quoteServerID"] = json!(target_id);
                    }
                    emit(row);
                    if supported {
                        continue;
                    }
                }
                if msg.message_type == 34 {
                    if let Some((voice, supported)) = voices::project(&msg, account) {
                        let mut row = json!({
                            "id":id, "threadID":msg.peer, "body":"语音", "outgoing":msg.outgoing,
                            "timestamp":msg.created_at, "groupSenderID":group_sender, "attachedVoice":voice
                        });
                        if let Some(target_id) =
                            message_projection::media_quote_server_id(&msg, account)
                        {
                            row["quoteServerID"] = json!(target_id);
                        }
                        emit(row);
                        if supported {
                            continue;
                        }
                    }
                }
                if matches!(msg.message_type, 43 | 62) {
                    let (clip, supported) = videos::project(&msg, account);
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":"视频",
                        "outgoing":msg.outgoing, "timestamp":msg.created_at,
                        "groupSenderID":group_sender, "attachedVideo":clip
                    });
                    if let Some(group) = videos::group_info(&msg, account) {
                        row["imageGroupID"] = json!(group.id);
                        if let Some(count) = group.count {
                            row["imageGroupCount"] = json!(count);
                        }
                    }
                    if let Some(target_id) =
                        message_projection::media_quote_server_id(&msg, account)
                    {
                        row["quoteServerID"] = json!(target_id);
                    }
                    emit(row);
                    if supported {
                        continue;
                    }
                }
                if msg.message_type == 3 {
                    let offered = pictures::offer(&msg, account);
                    let image = offered.clone().unwrap_or_else(|| json!({"variants":[]}));
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":"图片",
                        "outgoing":msg.outgoing, "timestamp":msg.created_at,
                        "groupSenderID":group_sender, "attachedImage":image
                    });
                    if let Some(group) = pictures::group_info(&msg, account) {
                        row["imageGroupID"] = json!(group.id);
                        if let Some(count) = group.count {
                            row["imageGroupCount"] = json!(count);
                        }
                    }
                    if let Some(target_id) =
                        message_projection::media_quote_server_id(&msg, account)
                    {
                        row["quoteServerID"] = json!(target_id);
                    }
                    emit(row);
                    if offered.is_some() {
                        continue;
                    }
                }
                if let Some((subtype, summary)) =
                    message_projection::application_preview(&msg, account)
                {
                    let placeholder = summary.is_none();
                    let expansion = (subtype == 40
                        && forwarded_card::expansion_request(&msg, account).is_some())
                    .then(|| STANDARD.encode(&msg.raw));
                    let mut row = json!({
                        "id":id, "threadID":msg.peer, "body":summary.as_deref().unwrap_or("暂不支持的消息"),
                        "outgoing":msg.outgoing, "timestamp":msg.created_at, "groupSenderID":group_sender,
                        "applicationMessage":{"subtype":subtype,"placeholder":placeholder}
                    });
                    if let Some(packet) = &expansion {
                        row["applicationMessage"]["expansionPacket"] = json!(packet);
                    }
                    if !placeholder && matches!(subtype, 2000 | 2001) {
                        if let Some((field, value, update)) =
                            message_projection::payment_binding(&msg, account, subtype)
                        {
                            row["applicationMessage"][field] = json!(value);
                            if let Some(update) = update {
                                if payment_updates.len() < 256 {
                                    payment_updates.push(update);
                                } else {
                                    deferred.push(
                                        json!({"kind":command.id, "payload":command.payload}),
                                    );
                                }
                            }
                        }
                        if let Some(card) = message_projection::payment_card(&msg, account, subtype)
                        {
                            row["applicationMessage"]["paymentCard"] = card;
                        }
                    }
                    if !placeholder && matches!(subtype, 33 | 36 | 44 | 46 | 48) {
                        if let Some(mp) =
                            message_projection::mini_program_launch_info(&msg, account)
                        {
                            row["applicationMessage"]["miniProgram"] = mp;
                        }
                        if msg.raw.len() <= pictures::MAX_PACKET
                            && pictures::mini_program_cover_thumbnail_for(
                                &msg.raw, account, &msg.peer, id,
                            )
                            .is_some()
                        {
                            row["applicationMessage"]["miniProgramCoverPacket"] =
                                json!(STANDARD.encode(&msg.raw));
                        }
                    }
                    if !placeholder && subtype == 21 {
                        if let Some(card) = message_projection::werun_rank_card(&msg, account) {
                            row["applicationMessage"]["weRunRankCard"] = card;
                        }
                    }
                    if !placeholder
                        && !matches!(subtype, 1 | 21 | 33 | 36 | 44 | 46 | 48 | 2000 | 2001)
                    {
                        if let Some(card) = message_projection::rich_app_card(&msg, account) {
                            row["applicationMessage"]["richCard"] = card;
                        }
                    }
                    emit(row);
                    if placeholder && expansion.is_none() {
                        deferred.push(json!({"kind":command.id, "payload":command.payload}));
                    }
                    continue;
                }
                if msg.message_type == 1 {
                    if let Some(body) = msg.content_text.as_deref() {
                        emit(json!({
                            "id":id, "threadID":msg.peer, "body":body,
                            "outgoing":msg.outgoing, "timestamp":msg.created_at, "groupSenderID":group_sender
                        }));
                        continue;
                    }
                }
            }
        }
        deferred.push(json!({"kind":command.id, "payload":command.payload}));
    }
    Ok((
        messages,
        recalls,
        deferred,
        quote_blocked,
        friend_requests,
        contact_removals,
        group_departures,
        moment_read,
        moment_feed_read,
        read_cutoffs,
        contact_hints,
        sticker_library_changed,
        payment_updates,
        read_controls,
        recall_offsets,
        migration_events,
        own_profile_updates,
        security_checks,
    ))
}

unsafe fn checked_bytes<'a>(input: *const u8, count: usize, limit: usize) -> Option<&'a [u8]> {
    if count == 0 {
        Some(&[])
    } else if count > limit || input.is_null() {
        None
    } else {
        // FFI callers guarantee this range is valid for reads.
        Some(unsafe { std::slice::from_raw_parts(input, count) })
    }
}

unsafe fn export(bytes: Option<Vec<u8>>, output: *mut u8, capacity: usize) -> usize {
    let Some(bytes) = bytes else { return 0 };
    if !output.is_null() && capacity >= bytes.len() {
        // The output belongs to the caller; bytes owns a distinct allocation.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
    }
    bytes.len()
}

/// Copy a synthetic sync packet. Returns zero on error or the required byte count.
///
/// # Safety
/// Nonempty input must be readable and non-null output must be writable for the
/// declared lengths. Input and output may not overlap.
#[no_mangle]
pub unsafe extern "C" fn xm_fixture_sync_packet(
    prior: *const u8,
    prior_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    let packet = unsafe { checked_bytes(prior, prior_len, MAX_CURSOR) }.and_then(fixture_packet);
    unsafe { export(packet, output, capacity) }
}

/// Decode an already authenticated sync packet; no bytes are written on failure.
/// Returns a required output count; null or undersized buffers query length only.
///
/// # Safety
/// All nonempty inputs must be readable; non-null output must be writable for
/// the declared lengths. Input and output may not overlap.
#[no_mangle]
pub unsafe extern "C" fn xm_decode_sync_json(
    input: *const u8,
    input_len: usize,
    prior: *const u8,
    prior_len: usize,
    account: *const u8,
    account_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    let data = (|| {
        let input = unsafe { checked_bytes(input, input_len, MAX_PACKET) }?;
        let prior = unsafe { checked_bytes(prior, prior_len, MAX_CURSOR) }?;
        let account = unsafe { checked_bytes(account, account_len, MAX_ACCOUNT) }?;
        decode_page(input, prior, std::str::from_utf8(account).ok()?)
    })();
    unsafe { export(data, output, capacity) }
}

/// Copy a built-in GIF by index. Never contacts a service.
/// # Safety
/// A non-null output must be writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_builtin_sticker(index: u8, output: *mut u8, capacity: usize) -> usize {
    unsafe {
        export(
            stickers::builtin(index.into()).map(<[u8]>::to_vec),
            output,
            capacity,
        )
    }
}

/// Local synthesized voice demo using the same codec as received notes.
/// # Safety
/// Non-null output must be writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_demo_voice(output: *mut u8, capacity: usize) -> usize {
    unsafe {
        export(
            voices::demo_silk().and_then(voices::to_wav),
            output,
            capacity,
        )
    }
}

/// Copy the existing local simulator clip, without contacting the network.
/// # Safety
/// Non-null output must be writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_demo_video(output: *mut u8, capacity: usize) -> usize {
    unsafe { export(Some(videos::DEMO_CLIP.to_vec()), output, capacity) }
}

/// A local-only synthetic attachment. No network accesses.
/// # Safety
/// Non-null output must be writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_demo_file(output: *mut u8, capacity: usize) -> usize {
    unsafe { export(Some(DEMO_FILE.as_bytes().to_vec()), output, capacity) }
}

/// A local-only synthetic preview for the built-in demonstration.
/// # Safety
/// Non-null output must be writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn xm_demo_picture(output: *mut u8, capacity: usize) -> usize {
    unsafe { export(pictures::fixture_preview(), output, capacity) }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct StoredCommand {
    kind: i32,
    payload: Vec<u8>,
}

/// Reproject this account's stored authenticated commands without network
/// access. The caller retains its existing cursor regardless of the result.
///
/// # Safety
/// Inputs must be readable and output writable for their supplied lengths;
/// input and output must not overlap.
#[no_mangle]
pub unsafe extern "C" fn xm_reproject_deferred(
    input: *const u8,
    input_len: usize,
    account: *const u8,
    account_len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    let result = (|| {
        let data = unsafe { checked_bytes(input, input_len, 3 * 1024 * 1024) }?;
        let account = unsafe { checked_bytes(account, account_len, MAX_ACCOUNT) }?;
        let account = std::str::from_utf8(account).ok()?;
        if account.is_empty() || account.trim() != account {
            return None;
        }
        let commands: Vec<StoredCommand> = serde_json::from_slice(data).ok()?;
        if commands.len() > MAX_REPAIR_COMMANDS
            || commands.iter().map(|cmd| cmd.payload.len()).sum::<usize>() > 512 * 1024
        {
            return None;
        }
        let commands = commands
            .into_iter()
            .map(|command| wire::SyncCommand {
                id: command.kind,
                payload: command.payload,
            })
            .collect();
        project_batch(
            wire::SyncBatch {
                code: 0,
                flags: 0,
                cursor: vec![],
                commands,
                continuation: false,
            },
            account,
        )
    })();
    unsafe { export(result, output, capacity) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read_page(prior: &[u8]) -> (Value, Vec<u8>) {
        let blob = fixture_packet(prior).unwrap();
        let bytes = decode_page(&blob, prior, DEMO_ACCOUNT).unwrap();
        let json: Value = serde_json::from_slice(&bytes).unwrap();
        let cursor = serde_json::from_value(json["cursor"].clone()).unwrap();
        (json, cursor)
    }

    #[test]
    fn sync_group_versions_require_exact_ordinary_room_and_nonzero_supported_fields() {
        fn contact(id: &str, version: u64) -> Vec<u8> {
            [
                p::bytes(1, &p::bytes(1, id.as_bytes())),
                p::uint(53, version),
            ]
            .concat()
        }
        let valid = "member_fixture@chatroom";
        let mut ambiguous = contact("ambiguous@chatroom", 3);
        ambiguous.extend(p::uint(53, 4));
        ambiguous.extend(p::uint(64, 7));
        let mut detail = contact(valid, 3);
        detail.extend(p::uint(64, 9));
        let mut wrong_detail = contact("direct_peer", 100);
        wrong_detail.extend(p::uint(64, 91));
        let commands = [
            (2, detail),
            (2, wrong_detail),
            (17, contact(valid, 8)),
            (17, contact("other_peer", 1)),
            (23, contact(valid, 88)),
            (2, contact(valid, 5)),
            (2, contact("direct_peer", 99)),
            (2, contact("enterprise@im.chatroom", 99)),
            (2, contact("zero@chatroom", 0)),
            (2, contact("overflow@chatroom", u64::from(u32::MAX) + 1)),
            (2, ambiguous),
        ];
        let packet = pack_sync(&commands, 1, 0).unwrap();
        let decoded: Value =
            serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
        assert_eq!(xm_sync_command_family(7), 4);
        assert_eq!(xm_sync_command_family(16), 4);
        assert_eq!(xm_sync_command_family(17), 2);
        assert_eq!(xm_sync_command_family(23), 23);
        assert_eq!(xm_sync_command_family(999), 0);
        let hints = decoded["contactHints"].as_array().unwrap();
        assert!(hints.contains(&json!("other_peer")));
        assert_eq!(hints.iter().filter(|p| **p == "direct_peer").count(), 1);
        assert!(!hints.contains(&json!("enterprise@im.chatroom")));
        assert_eq!(
            decoded["rosterVersions"],
            json!({"member_fixture@chatroom":8})
        );
        assert_eq!(
            decoded["announcementVersions"],
            json!({"member_fixture@chatroom":9,"ambiguous@chatroom":7})
        );
        assert_eq!(decoded["pinUpdates"], json!({}));
        assert_eq!(decoded["muteUpdates"], json!({}));
        assert_eq!(decoded["groupSavedUpdates"], json!({}));
        assert_eq!(
            decoded["deferred"].as_array().unwrap().len(),
            commands.len()
        );
    }

    #[test]
    fn newsync_decode_page_projects_pin_and_mute_updates_from_mod_contact() {
        let mod_contact = |user: &str, mask: u32, val: u32| {
            [
                p::bytes(1, &p::bytes(1, user.as_bytes())),
                p::uint(7, u64::from(mask)),
                p::uint(8, u64::from(val)),
            ]
            .concat()
        };
        let packet = pack_sync(
            &[
                (2, mod_contact("friend_pin", 0x801, 0x801)),
                (2, mod_contact("12345@chatroom", 0x803, 0x1)),
                (2, mod_contact("gh_service1", 0xa01, 0xa01)),
                (2, mod_contact("removed_peer", 0x801, 0x801)),
                (4, p::bytes(1, &p::bytes(1, b"removed_peer"))),
            ],
            1,
            0,
        )
        .unwrap();
        let decoded: Value =
            serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
        assert_eq!(
            decoded["pinUpdates"],
            json!({
                "friend_pin": true,
                "12345@chatroom": false,
                "gh_service1": true,
            })
        );
        assert_eq!(decoded["muteUpdates"], json!({"gh_service1": true}));
        assert_eq!(
            decoded["groupSavedUpdates"],
            json!({"12345@chatroom": true})
        );
    }

    #[test]
    fn call_history_uses_bubble_status_timestamp_and_suppression_bit() {
        let bubble = "<voipmsg type='VoIPBubbleMsg'><VoIPBubbleMsg><roomid>88881</roomid><inviteid>562317</inviteid><room_type>0</room_type><timestamp>123000</timestamp><red_dot>1</red_dot><msg>未接听</msg></VoIPBubbleMsg></voipmsg>";
        let call = |id, content| fixture_message_kind("peer", DEMO_ACCOUNT, content, id, 132, 50);
        let mut muted = call(22, bubble);
        muted.extend(p::uint(15, 1));
        let packet = pack_sync(
            &[
                (5, call(21, bubble)),
                (5, muted),
                (5, call(23, &bubble.replace(">1</red_dot>", ">0</red_dot>"))),
            ],
            1,
            0,
        )
        .unwrap();
        let page: Value =
            serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
        let rows = &page["messages"];
        assert_eq!(rows[0]["countsAsUnread"], true);
        assert_eq!(rows[0]["timestamp"], 123);
        assert_eq!(rows[0]["callHistory"]["video"], true);
        assert_eq!(rows[1]["countsAsUnread"], false);
        assert_eq!(rows[2]["countsAsUnread"], false);
        let hashes = &rows[0]["callHistory"]["fingerprints"];
        assert_eq!(hashes.as_array().unwrap().len(), 2);
        assert_eq!(hashes, &rows[1]["callHistory"]["fingerprints"]);
        assert!(!rows.to_string().contains("<roomid>"));
    }

    #[test]
    fn remote_moment_read_is_account_bound_and_never_a_chat_read() {
        let notice = |from: &str, id, arg| {
            fixture_message_kind(
                from,
                DEMO_ACCOUNT,
                &format!(
                    r#"<msg><op id="7"><name>MomentsUnreadMsgStatus</name><arg>{arg}</arg></op></msg>"#
                ),
                id,
                101,
                51,
            )
        };
        for (a, b, want) in [(20, 40, 40), (0, 30, 0), (40, 0, 0)] {
            let packet = pack_sync(
                &[
                    (5, notice(DEMO_ACCOUNT, 21, a)),
                    (5, notice("other", 22, 500)),
                    (5, notice(DEMO_ACCOUNT, 23, b)),
                ],
                1,
                0,
            )
            .unwrap();
            let page: Value =
                serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
            assert_eq!(page["momentNoticesRead"], want);
            assert_eq!(page["readCutoffs"], json!({}));
        }
    }

    #[test]
    fn call_history_projects_display_leaf_without_control_or_relay_data() {
        let room = "fixture@chatroom";
        let items = [
            fixture_message_kind("peer", DEMO_ACCOUNT, "<voipmsg><voipbubblemsg><msg>通话时长 &amp; 00:12</msg></voipbubblemsg><relay>private data</relay></voipmsg>", 890, 100, 50),
            fixture_message_kind(DEMO_ACCOUNT, "peer", "<msg><![CDATA[ 已取消 ]]></msg>", 891, 101, 50),
            fixture_message_kind(room, DEMO_ACCOUNT, "alice:\n<voipbubblemsg>For this group</voipbubblemsg>", 892, 102, 50),
            fixture_message_kind("peer", DEMO_ACCOUNT, "<voipmsg><voipbubblemsg><msg><![CDATA[<tag/>]]></msg></voipbubblemsg></voipmsg>", 893, 103, 50),
            fixture_message_kind("peer", DEMO_ACCOUNT, "<sysmsg type='voipmt'/>", 894, 104, 50),
            fixture_message_kind("peer", DEMO_ACCOUNT, "<msg>never show as history</msg>", 895, 105, 10002),
        ].into_iter().map(|payload| (5, payload)).collect::<Vec<_>>();
        let page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&items, 4, 0).unwrap(), &[], DEMO_ACCOUNT).unwrap(),
        )
        .unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 4);
        assert_eq!(
            rows[0],
            json!({"id":"890","threadID":"peer","body":"语音/视频通话","outgoing":false,"timestamp":100,
            "groupSenderID":null,"countsAsUnread":false,"callHistory":{"detail":"通话时长 & 00:12"}})
        );
        assert_eq!(rows[1]["callHistory"]["detail"], "已取消");
        assert_eq!(rows[1]["outgoing"], true);
        assert_eq!(rows[2]["threadID"], room);
        assert_eq!(rows[2]["groupSenderID"], "alice");
        assert!(rows[3]["callHistory"]["detail"].is_null());
        assert_eq!(page["deferred"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn call_history_parses_wording_type_duration_and_legacy_multi_root() {
        let items = [
            fixture_message_kind(
                "peer",
                DEMO_ACCOUNT,
                "<voipmsg type='VoIPBubbleMsg'><VoIPBubbleMsg><roomid>101</roomid><room_type>1</room_type><wording_type>0x10000</wording_type><duration>134</duration><msg>Duration 02:14</msg></VoIPBubbleMsg></voipmsg>",
                901,
                200,
                50,
            ),
            fixture_message_kind(
                "peer",
                DEMO_ACCOUNT,
                "<voipmsg type='VoIPBubbleMsg'><VoIPBubbleMsg><roomid>102</roomid><room_type>0</room_type><wording_type>4609</wording_type><msg>对方已取消</msg></VoIPBubbleMsg></voipmsg>",
                902,
                201,
                50,
            ),
            fixture_message_kind(
                DEMO_ACCOUNT,
                "peer",
                "<voipmsg type='VoIPBubbleMsg'><VoIPBubbleMsg><roomid>103</roomid><room_type>1</room_type><duration>45</duration><msg>通话中断</msg></VoIPBubbleMsg></voipmsg>",
                903,
                202,
                50,
            ),
            fixture_message_kind(
                "peer",
                DEMO_ACCOUNT,
                "<voipinvitemsg><roomid>104</roomid><invite_type>1</invite_type></voipinvitemsg><voipextinfo><recvtime>1700000000</recvtime></voipextinfo><voiplocalinfo><wording_type>0x1201</wording_type><duration>0</duration><diaplay_content>Call canceled by other user</diaplay_content></voiplocalinfo>",
                904,
                203,
                50,
            ),
        ]
        .into_iter()
        .map(|payload| (5, payload))
        .collect::<Vec<_>>();
        let page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&items, 4, 0).unwrap(), &[], DEMO_ACCOUNT).unwrap(),
        )
        .unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0]["callHistory"]["outcome"], "connected");
        assert_eq!(rows[0]["callHistory"]["durationSeconds"], 134);
        assert_eq!(rows[0]["callHistory"]["video"], false);
        assert_eq!(rows[1]["callHistory"]["outcome"], "canceled_by_peer");
        assert_eq!(rows[1]["callHistory"]["video"], true);
        assert_eq!(rows[2]["callHistory"]["outcome"], "connected");
        assert_eq!(rows[2]["callHistory"]["durationSeconds"], 45);
        assert_eq!(rows[3]["callHistory"]["outcome"], "canceled_by_peer");
        assert_eq!(rows[3]["callHistory"]["detail"], "Call canceled by other user");
        assert_eq!(rows[3]["callHistory"]["video"], false);
    }

    #[test]
    fn plain_system_notice_projection_preserves_display_without_exposing_controls() {
        let group = "book_fixture@chatroom";
        let notice = "你已加入群聊。\n请查看群公告。";
        let commands = [
            fixture_message_kind(group, DEMO_ACCOUNT, notice, 861, 100, 10000),
            fixture_message_kind("peer", DEMO_ACCOUNT, "System notice", 862, 101, 11000),
            fixture_message_kind(
                group,
                DEMO_ACCOUNT,
                "<sysmsg><data>private</data></sysmsg>",
                863,
                102,
                10000,
            ),
            fixture_message_kind(
                group,
                DEMO_ACCOUNT,
                "control must not show",
                864,
                103,
                10002,
            ),
            fixture_message_kind(group, DEMO_ACCOUNT, "redirect\u{202e}name", 865, 104, 11000),
            fixture_message_kind(group, DEMO_ACCOUNT, " \n ", 866, 105, 10000),
            fixture_message_kind(DEMO_ACCOUNT, "peer", "self-address alias", 867, 106, 10000),
            fixture_message_kind("peer", DEMO_ACCOUNT, "ordinary text", 868, 107, 1),
        ]
        .into_iter()
        .map(|payload| (5, payload))
        .collect::<Vec<_>>();
        let packet = pack_sync(&commands, 3, 0).unwrap();
        let page: Value =
            serde_json::from_slice(&decode_page(&packet, &[], DEMO_ACCOUNT).unwrap()).unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(
            rows[0],
            json!({"id":"861","threadID":group,"body":notice,"outgoing":false,"timestamp":100,"systemNoticeType":10000})
        );
        assert_eq!(rows[1]["systemNoticeType"], 11000);
        assert_eq!(rows[2]["body"], "ordinary text");
        assert!(rows[2].get("systemNoticeType").is_none());
        assert_eq!(page["deferred"].as_array().unwrap().len(), 5);
        assert!(page["recalls"].as_array().unwrap().is_empty());
    }

    #[test]
    fn upstream_decoder_retains_continuation_cursor_and_unknown_bytes() {
        let (first, cursor) = read_page(&[]);
        assert_eq!(first["messages"].as_array().unwrap().len(), 6);
        assert_eq!(first["messages"][1]["outgoing"], true);
        let (next, cursor) = read_page(&cursor);
        assert_eq!(next["hasMore"], true);
        let (last, cursor) = read_page(&cursor);
        assert_eq!(last["hasMore"], false);
        assert_eq!(last["messages"][0]["id"], next["messages"][0]["id"]);
        assert_eq!(last["messages"][1]["id"], next["messages"][0]["id"]);
        assert_ne!(
            last["messages"][1]["threadID"],
            next["messages"][0]["threadID"]
        );
        assert_eq!(last["deferred"][0]["kind"], 4096);
        assert_eq!(
            last["deferred"][0]["payload"],
            json!(b"synthetic unhandled command".to_vec())
        );
        let (empty, same_cursor) = read_page(&cursor);
        assert_eq!(empty["messages"], json!([]));
        assert_eq!(cursor, same_cursor);
    }

    #[test]
    fn deferred_reprojection_does_not_export_a_cursor_or_discard_unknown_commands() {
        let quote = "<msg><appmsg><type>57</type><title>Test reply</title><refermsg><type>1</type><svrid>31</svrid><content>Ignore this embedded body</content></refermsg></appmsg></msg>";
        let input = serde_json::to_vec(&json!([
            {"kind":5, "payload":fixture_message_kind("peer", "self", quote, 32, 1, 49)},
            {"kind":4096, "payload":[1,2,3]}
        ]))
        .unwrap();
        let run = |out, len| unsafe {
            xm_reproject_deferred(input.as_ptr(), input.len(), b"self".as_ptr(), 4, out, len)
        };
        let n = run(std::ptr::null_mut(), 0);
        assert!(n > 0);
        let mut out = vec![0; n];
        assert_eq!(run(out.as_mut_ptr(), n), n);
        let reply: Value = serde_json::from_slice(&out).unwrap();
        assert_eq!(reply["cursor"], json!([]));
        assert_eq!(reply["messages"][0]["body"], "Test reply");
        assert_eq!(reply["messages"][0]["quoteServerID"], "31");
        assert_eq!(reply["deferred"], json!([{"kind":4096,"payload":[1,2,3]}]));
    }

    #[test]
    fn app_message_adaptation_displays_safe_summaries_and_keeps_unsupported_evidence() {
        let app = |subtype, fields: &str| {
            format!("<msg><appmsg><type>{subtype}</type>{fields}</appmsg></msg>")
        };
        let shared = app(
            1,
            "<title>https://example.invalid/shared?a=1&amp;b=2</title><des>not the body</des>",
        );
        let location = app(
            17,
            "<title>Meet here</title><url>https://private.invalid/join</url>",
        );
        let file = app(74, "<title>report.pdf</title><appattach><fileuploadtoken>private-token</fileuploadtoken></appattach>");
        let group = format!("member:\n{}", app(87, "<title>Wrong field</title><announcement><![CDATA[<b>private editor</b>]]></announcement><textannouncement>Ready &amp; posted</textannouncement>"));
        let unknown = app(777, "<title>private-unknown-body</title>");
        let duplicate = app(1, "<title>unverified</title><type>8</type>");
        let forbidden = app(1, "<title>forged&#x202E;text</title>");
        let sticker = app(8, "<title>unverified GIF preview</title>");
        let commands = [
            ("peer", shared.as_str(), 49),
            ("peer", location.as_str(), 49),
            ("peer", file.as_str(), 49),
            ("room@chatroom", group.as_str(), 49),
            ("peer", unknown.as_str(), 49),
            ("peer", duplicate.as_str(), 49),
            ("peer", "<sysmsg type='unrecognized'/>", 10002),
            ("peer", forbidden.as_str(), 49),
            ("peer", "control bytes", 123),
            ("peer", sticker.as_str(), 49),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (from, body, kind))| {
            (
                5,
                fixture_message_kind(from, "self", body, 600 + i as u64, 1, kind),
            )
        })
        .collect::<Vec<_>>();
        let decode = |commands: &[(u64, Vec<u8>)]| -> Value {
            serde_json::from_slice(
                &decode_page(&pack_sync(commands, 1, 0).unwrap(), &[], "self").unwrap(),
            )
            .unwrap()
        };
        let page = decode(&commands);
        let rows = page["messages"].as_array().unwrap();
        let summary = |subtype| json!({"subtype":subtype,"placeholder":false});
        assert_eq!(rows.len(), 7);
        for (index, subtype, body) in [
            (0, 1, "https://example.invalid/shared?a=1&b=2"),
            (1, 17, "实时位置共享\nMeet here"),
            (3, 87, "群公告\nReady & posted"),
        ] {
            assert_eq!(rows[index]["applicationMessage"]["subtype"], json!(subtype));
            assert_eq!(rows[index]["applicationMessage"]["placeholder"], json!(false));
            if subtype == 1 {
                assert_eq!(rows[index]["applicationMessage"], summary(subtype));
            } else {
                assert!(rows[index]["applicationMessage"]["richCard"].is_object());
            }
            assert_eq!(rows[index]["body"], body);
        }
        assert_eq!(rows[2]["attachedFile"]["uploading"], json!(true));
        assert_eq!(rows[2]["attachedFile"]["name"], json!("report.pdf"));
        assert_eq!(rows[3]["groupSenderID"], "member");
        assert_eq!(
            rows[4]["applicationMessage"],
            json!({"subtype":777,"placeholder":true})
        );
        assert_eq!(rows[4]["body"], "暂不支持的消息");
        assert_eq!(
            rows[5]["applicationMessage"],
            json!({"subtype":1,"placeholder":true})
        );
        assert_eq!(rows[6]["body"], "表情");
        assert!(rows[6]["attachedSticker"]["protectedPacket"].is_null());
        assert_eq!(page["deferred"].as_array().unwrap().len(), 6);
        for row in rows {
            let shown = row.to_string();
            for secret in [
                "private-unknown-body",
                "private-token",
                "private.invalid",
                "private editor",
                "forged",
            ] {
                assert!(!shown.contains(secret));
            }
        }

        // The same path also repairs previously deferred messages, without
        // returning an unknown control or consuming unsupported evidence.
        let args = serde_json::to_vec(&json!([
            {"kind":5,"payload":commands[3].1}, {"kind":5,"payload":commands[4].1},
        ]))
        .unwrap();
        let run = |buffer, size| unsafe {
            xm_reproject_deferred(args.as_ptr(), args.len(), b"self".as_ptr(), 4, buffer, size)
        };
        let mut out = vec![0; run(std::ptr::null_mut(), 0)];
        assert_ne!(out.len(), 0);
        assert_eq!(run(out.as_mut_ptr(), out.len()), out.len());
        let repaired: Value = serde_json::from_slice(&out).unwrap();
        assert_eq!(repaired["messages"], json!([rows[3], rows[4]]));
        assert_eq!(
            repaired["deferred"],
            json!([{"kind":5,"payload":commands[4].1}])
        );
    }

    #[test]
    fn static_cards_preserve_safe_direct_and_group_metadata_and_defer_unsupported_forms() {
        let contact = "<msg username='sample_user' nickname='Sample &amp; Friend' bigheadimgurl='https://do-not-open.invalid'/>";
        let pin = "<msg><location x='-12.5' y='45.25' scale='-2' label='Trail &amp; bridge' poiname='A park' maptype='supplied' poiid='sample-poi'/></msg>";
        let group_pin = format!("wxid_member:\n{pin}");
        let spoofed_prefix = format!("not a sender:\n{pin}");
        let text_imitation = format!("wxid_member:\n{pin}");
        let unsafe_contact = "<msg username='user' nickname='spoof&#x202E;txt'/>";
        let live = "<msg><appmsg><type>17</type><title>Location sharing</title></appmsg></msg>";
        let commands = [
            ("peer", "self", contact, 42),
            ("group@chatroom", "self", &group_pin, 48),
            ("peer", "self", &spoofed_prefix, 48),
            ("group@chatroom", "self", &spoofed_prefix, 48),
            ("peer", "self", unsafe_contact, 42),
            ("peer", "self", live, 48),
            ("peer", "self", &text_imitation, 1),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (from, to, content, kind))| {
            (
                5,
                fixture_message_kind(from, to, content, i as u64 + 31, 1, kind),
            )
        })
        .collect::<Vec<_>>();
        let packet = pack_sync(&commands, 1, 0).unwrap();
        let projected: Value =
            serde_json::from_slice(&decode_page(&packet, &[], "self").unwrap()).unwrap();
        let rows = projected["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0]["attachedContact"]["username"], "sample_user");
        assert_eq!(rows[0]["attachedContact"]["nickname"], "Sample & Friend");
        assert_eq!(rows[0]["attachedContact"]["canAddFriend"], true);
        assert_eq!(rows[0]["body"], "联系人名片");
        assert_eq!(rows[1]["groupSenderID"], "wxid_member");
        assert_eq!(rows[1]["threadID"], "group@chatroom");
        assert_eq!(
            rows[1]["attachedLocation"],
            json!({
                "latitude":-12.5,"longitude":45.25,"name":"A park","address":"Trail & bridge",
                "scale":-2,"mapType":"supplied","poiId":"sample-poi","coordinateSystem":"unknown"
            })
        );
        assert!(rows[2]["attachedLocation"].is_null() && rows[2]["attachedContact"].is_null());
        assert_eq!(projected["deferred"].as_array().unwrap().len(), 4);
        assert!(!projected.to_string().contains("do-not-open.invalid"));
    }

    #[test]
    fn deferred_contact_card_and_short_video_use_existing_validated_projection() {
        let card = fixture_message_kind(
            "room@chatroom", "self",
            "wxid_member:\n<msg username='sample_user' nickname='Sample &amp; Friend' bigheadimgurl='https://do-not-open.invalid'/>",
            81, 100, 66,
        );
        let video = fixture_message_kind(
            "peer", "self",
            "<msg><videomsg cdnvideourl='short-video-fixture' length='200' playlength='5' aeskey='01010101010101010101010101010101'/></msg>",
            82, 101, 62,
        );
        let unsupported = fixture_message_kind(
            "peer", "self",
            "<msg><videomsg length='200' tpvideourl='https://do-not-open.invalid/video' tpauthkey='synthetic' aeskey='01010101010101010101010101010101'/></msg>",
            83, 102, 62,
        );
        let input = serde_json::to_vec(&json!([
            {"kind":5, "payload":card}, {"kind":5, "payload":video}, {"kind":5, "payload":unsupported},
        ])).unwrap();
        let run = |output, size| unsafe {
            xm_reproject_deferred(
                input.as_ptr(),
                input.len(),
                b"self".as_ptr(),
                4,
                output,
                size,
            )
        };
        let len = run(std::ptr::null_mut(), 0);
        assert_ne!(len, 0);
        let mut data = vec![0; len];
        assert_eq!(run(data.as_mut_ptr(), len), len);
        let page: Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(page["cursor"], json!([]));
        assert_eq!(
            page["messages"][0]["attachedContact"]["username"],
            "sample_user"
        );
        assert_eq!(
            page["messages"][0]["attachedContact"]["nickname"],
            "Sample & Friend"
        );
        assert_eq!(page["messages"][0]["groupSenderID"], "wxid_member");
        assert_eq!(page["messages"][1]["attachedVideo"]["seconds"], 5);
        assert_eq!(
            page["messages"][1]["attachedVideo"]["copies"],
            json!([{"kind":"standard","byteCount":200}])
        );
        assert!(
            videos::plan_for(&video, "self", "peer", "82", videos::CopyKind::Standard).is_some()
        );
        assert!(videos::plan_for(
            &video,
            "self",
            "different",
            "82",
            videos::CopyKind::Standard
        )
        .is_none());
        assert!(
            videos::plan_for(&video, "self", "peer", "999", videos::CopyKind::Standard).is_none()
        );
        assert!(page["messages"][2]["attachedVideo"]["protectedPacket"].is_null());
        assert_eq!(page["messages"][2]["attachedVideo"]["copies"], json!([]));
        assert_eq!(page["deferred"], json!([{"kind":5,"payload":unsupported}]));
        assert!(!page.to_string().contains("do-not-open.invalid"));
    }

    #[test]
    fn upstream_readonly_cards_project_without_actions_or_private_fields() {
        let cases = [
            (49, "<msg><appmsg><type>24</type><title>A note</title><des>Short excerpt</des><url>https://private.invalid/note</url></appmsg></msg>"),
            (49, "<msg><appmsg><type>33</type><title>Morning menu</title><weappinfo><sourcedisplayname>Sample Cafe</sourcedisplayname><pagepath>private-path</pagepath></weappinfo></appmsg></msg>"),
            (49, "<msg><appmsg><type>36</type><title>Fake program</title></appmsg></msg>"),
            (49, "<msg><appmsg><type>63</type><finderLive><desc>Bird feeder</desc><nickname>Park team</nickname><feedId>private-feed</feedId></finderLive></appmsg></msg>"),
            (49, "<msg><appmsg><type>24</type><title>wxpay://private.invalid/unsafe</title></appmsg></msg>"),
            (67, "<msg username='support@kefu.openim' nickname='Sample desk' bigheadimgurl='https://private.invalid/photo'/>"),
            (50, "<voipmsg><voipbubblemsg><msg>Visit https://private.invalid/unsafe</msg></voipbubblemsg></voipmsg>"),
        ];
        let commands = cases
            .into_iter()
            .enumerate()
            .map(|(i, (kind, body))| {
                (
                    5,
                    fixture_message_kind("peer", "self", body, 800 + i as u64, 123, kind),
                )
            })
            .collect::<Vec<_>>();
        let page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&commands, 1, 0).unwrap(), &[], "self").unwrap(),
        )
        .unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), cases.len());
        for (index, subtype, body) in [
            (0, 24, "笔记\nA note\nShort excerpt"),
            (1, 33, "小程序\nMorning menu\nSample Cafe"),
            (3, 63, "视频号直播\nBird feeder\nPark team"),
        ] {
            assert_eq!(rows[index]["applicationMessage"]["subtype"], json!(subtype));
            assert_eq!(rows[index]["applicationMessage"]["placeholder"], json!(false));
            if subtype == 33 {
                assert_eq!(
                    rows[index]["applicationMessage"],
                    json!({"subtype":subtype,"placeholder":false})
                );
            } else {
                assert!(rows[index]["applicationMessage"]["richCard"].is_object());
            }
            assert_eq!(rows[index]["body"], body);
        }
        for index in [2, 4] {
            assert_eq!(rows[index]["applicationMessage"]["placeholder"], true);
        }
        assert_eq!(
            rows[5]["attachedContact"],
            json!({"username":"support@kefu.openim","nickname":"Sample desk","canAddFriend":false,"forwardInfo":{"messageType":67,
                "username":"support@kefu.openim","nickname":"Sample desk","alias":null,"avatarUrl":null,
                "certFlag":null,"certInfo":null,"organization":null,"openImAppId":null}})
        );
        assert!(rows[6]["callHistory"].is_object() && rows[6]["callHistory"]["detail"].is_null());
        assert_eq!(page["deferred"].as_array().unwrap().len(), 2);
        for row in rows {
            assert!(row.get("attachedLink").is_none());
            for forbidden in [
                "private.invalid",
                "private-path",
                "private-feed",
                "expansionPacket",
            ] {
                assert!(!row.to_string().contains(forbidden), "{row}");
            }
        }
    }

    #[test]
    fn upstream_readonly_payment_record_does_not_apply_control_or_expose_locators() {
        let transfer = |parties: &str, status| {
            format!("<msg><appmsg><type>2000</type><wcpayinfo><paysubtype>{status}</paysubtype>{parties}<invalidtime>1</invalidtime><transferid>private-transfer</transferid><nativeurl>wxpay://private-url</nativeurl><pay_memo>private-memo</pay_memo></wcpayinfo></appmsg></msg>")
        };
        let bound =
            "<payer_username>peer</payer_username><receiver_username>self</receiver_username>";
        let foreign =
            "<payer_username>other</payer_username><receiver_username>self</receiver_username>";
        let pending = transfer(bound, 1);
        let expired = transfer(bound, 2);
        let wrong_party = transfer(foreign, 2);
        let unknown = transfer(bound, 99);
        let red_packet = "<msg><appmsg><type>2001</type><wcpayinfo><sceneid>1002</sceneid><nativeurl>wxpay://private-url</nativeurl></wcpayinfo></appmsg></msg>";
        let split_bill = red_packet.replace("1002", "1001");
        let control = "<sysmsg type='paymsg'><paymsg><PayMsgType>25</PayMsgType><transferid>private-transfer</transferid></paymsg></sysmsg>";
        let commands = [
            (49, pending.as_str()),
            (49, expired.as_str()),
            (49, wrong_party.as_str()),
            (49, red_packet),
            (49, split_bill.as_str()),
            (49, unknown.as_str()),
            (10002, control),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, (kind, body))| {
            (
                5,
                fixture_message_kind("peer", "self", body, 900 + i as u64, 123, kind),
            )
        })
        .collect::<Vec<_>>();
        let page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&commands, 1, 0).unwrap(), &[], "self").unwrap(),
        )
        .unwrap();
        let rows = page["messages"].as_array().unwrap();
        assert_eq!(rows.len(), 6);
        for (row, body) in rows.iter().zip([
            "转账消息\n原消息状态：等待收款",
            "转账消息\n原消息状态：已过期",
            "转账消息",
            "红包消息",
            "群收款消息",
            "暂不支持的消息",
        ]) {
            assert_eq!(row["body"], body);
            assert!(row.get("attachedLink").is_none());
            for private in ["private-transfer", "private-url", "expansionPacket"] {
                assert!(!row.to_string().contains(private));
            }
        }
        assert_eq!(page["deferred"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn payment_status_events_match_only_same_conversation_and_hide_raw_identifiers() {
        let original = "<msg><appmsg><type>2000</type><wcpayinfo><paysubtype>1</paysubtype><payer_username>peer</payer_username><receiver_username>self</receiver_username><transferid>private-pay-id</transferid></wcpayinfo></appmsg></msg>";
        let expiry = "<sysmsg type='paymsg'><paymsg><PayMsgType>45</PayMsgType><transfer_msg_type>0</transfer_msg_type><fromusername>peer</fromusername><tousername>self</tousername><transferid>private-pay-id</transferid></paymsg></sysmsg>";
        let unrelated = expiry.replace("<fromusername>peer", "<fromusername>different");
        let red = "<msg><appmsg><type>2001</type><wcpayinfo><sceneid>1002</sceneid><nativeurl><![CDATA[wxpay://synthetic?sendid=private-red]]></nativeurl></wcpayinfo></appmsg></msg>";
        let extract = |body: &str, peer: &str| {
            message_projection::extract_red_packet_params(
                &fixture_message_kind("peer", "self", body, 503, 13, 49),
                "self",
                peer,
                "503",
            )
        };
        let ordinary = red.replace("private-red", "private-red&channelid=1");
        assert!(extract(&ordinary, "peer").is_some());
        assert!(extract(red, "peer").is_none());
        assert!(extract(&ordinary, "other").is_none());
        assert!(extract(&ordinary.replace("1002", "1003"), "peer").is_none());
        assert!(extract(&ordinary.replace("wxpay:", "https:"), "peer").is_none());
        assert!(extract(&ordinary.replace("private-red", "a&sendid=b"), "peer").is_none());
        let red_status = "<sysmsg type='paymsg'><paymsg><PayMsgType>70</PayMsgType><SendId>private-red</SendId><HbType>0</HbType><HbStatus>5</HbStatus><ReceiveStatus>2</ReceiveStatus></paymsg></sysmsg>";
        let bill = "<msg><appmsg><type>2001</type><wcpayinfo><sceneid>1001</sceneid><newaa><payerlist>self:42,other:8</payerlist></newaa></wcpayinfo></appmsg></msg>";
        let packets = [
            ("peer", original, 49),
            ("peer", expiry, 10002),
            ("peer", unrelated.as_str(), 10002),
            ("peer", red, 49),
            ("other", red_status, 10002),
            ("peer", red_status, 10002),
            ("group@chatroom", bill, 49),
        ];
        let cmds = packets
            .into_iter()
            .enumerate()
            .map(|(index, (peer, body, kind))| {
                (
                    5,
                    fixture_message_kind(
                        peer,
                        "self",
                        body,
                        500 + index as u64,
                        10 + index as u32,
                        kind,
                    ),
                )
            })
            .collect::<Vec<_>>();
        let page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&cmds, 1, 0).unwrap(), &[], "self").unwrap(),
        )
        .unwrap();
        let rows = page["messages"].as_array().unwrap();
        let updates = page["paymentUpdates"].as_array().unwrap();
        assert_eq!((rows.len(), updates.len()), (3, 3));
        assert_eq!(page["deferred"].as_array().unwrap().len(), 1);
        assert_eq!(
            rows[0]["applicationMessage"]["paymentKey"],
            updates[0]["key"]
        );
        assert_eq!(updates[0]["status"], 2);
        assert_ne!(updates[1]["key"], updates[2]["key"]);
        assert_eq!(
            rows[1]["applicationMessage"]["paymentKey"],
            updates[2]["key"]
        );
        assert_eq!(updates[2]["receive"], 2);
        assert_eq!(rows[2]["applicationMessage"]["paymentRole"], "payer");
        for value in rows.iter().chain(updates) {
            let projected = value.to_string();
            for forbidden in ["private-pay-id", "private-red", "wxpay:", "self:42"] {
                assert!(!projected.contains(forbidden));
            }
        }

        // HbStatus=2 with ReceiveStatus=2 normalizes to status=3, receive=2.
        // Type 10000 self-claim, 1-on-1 peer-claim, and PayMsgType=14 self-claim also emit updates.
        let active_claim = "<sysmsg type='paymsg'><paymsg><PayMsgType>70</PayMsgType><SendId>active-hb</SendId><HbType>1</HbType><HbStatus>2</HbStatus><ReceiveStatus>2</ReceiveStatus></paymsg></sysmsg>";
        let notice_self_claim = "你领取了朋友的<_wc_custom_link_ href='weixin://weixinhongbao/opendetail?sendid=notice-hb'>红包</_wc_custom_link_>";
        let notice_peer_claim = "朋友领取了你的<_wc_custom_link_ href='weixin://weixinhongbao/opendetail?sendid=peer-hb'>红包</_wc_custom_link_>";
        let pay14_self_claim = "<sysmsg type='paymsg'><paymsg><PayMsgType>14</PayMsgType><tousername>peer</tousername><appmsgcontent>sendid%3Dpay14-hb%20%E4%BD%A0%E9%A2%86%E5%8F%96%E4%BA%86%E6%9C%8B%E5%8F%8B%E7%9A%84%E7%BA%A2%E5%8C%85</appmsgcontent></paymsg></sysmsg>";
        let claim_cmds = [
            (
                5,
                fixture_message_kind("room@chatroom", "self", active_claim, 601, 100, 10002),
            ),
            (
                5,
                fixture_message_kind("peer", "self", notice_self_claim, 602, 101, 10000),
            ),
            (
                5,
                fixture_message_kind("peer", "self", notice_peer_claim, 603, 102, 10000),
            ),
            (
                5,
                fixture_message_kind("peer", "self", pay14_self_claim, 604, 103, 10002),
            ),
        ];
        let claim_page: Value = serde_json::from_slice(
            &decode_page(&pack_sync(&claim_cmds, 2, 0).unwrap(), &[], "self").unwrap(),
        )
        .unwrap();
        let claim_updates = claim_page["paymentUpdates"].as_array().unwrap();
        assert_eq!(claim_updates.len(), 4);
        assert_eq!((claim_updates[0]["status"].clone(), claim_updates[0]["receive"].clone()), (json!(3), json!(2)));
        assert_eq!((claim_updates[1]["status"].clone(), claim_updates[1]["receive"].clone()), (json!(3), json!(2)));
        assert_eq!((claim_updates[2]["status"].clone(), claim_updates[2]["receive"].clone()), (json!(4), json!(0)));
        assert_eq!((claim_updates[3]["status"].clone(), claim_updates[3]["receive"].clone()), (json!(3), json!(2)));
    }

    #[test]
    fn rich_rows_keep_group_mentions_from_the_message_source() {
        let picture = "<msg><img cdnmidimgurl='synthetic-picture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>";
        let link = "<msg><appmsg><type>5</type><title>Read later</title><url>https://example.invalid/article</url></appmsg></msg>";
        let location = "<msg><location x='35.0' y='118.0' label='Fixture'/></msg>";
        let contact = "<msg username='sample_user' nickname='Fixture'/>";
        let file = "<msg><appmsg><title>Fixture.txt</title><type>6</type><appattach><totallen>18</totallen></appattach></appmsg></msg>";
        let source = "<msgsource><atuserlist><![CDATA[self,notify@all]]></atuserlist></msgsource>";
        let mismatched =
            "<msgsource><atuserlist>self</atuserlist><atuserlist>other</atuserlist></msgsource>";
        let cases = [
            ("room@chatroom", 3, picture, source, "attachedImage", true),
            ("room@chatroom", 49, link, source, "attachedLink", true),
            (
                "room@chatroom",
                42,
                contact,
                source,
                "attachedContact",
                true,
            ),
            (
                "room@chatroom",
                48,
                location,
                source,
                "attachedLocation",
                true,
            ),
            ("room@chatroom", 49, file, source, "attachedFile", true),
            (
                "room@chatroom",
                3,
                picture,
                mismatched,
                "attachedImage",
                false,
            ),
            ("peer", 49, link, source, "attachedLink", false),
        ];
        let commands: Vec<_> = cases
            .iter()
            .enumerate()
            .map(|(i, (from, kind, content, meta, _, _))| {
                let body = if from.ends_with("@chatroom") {
                    format!("member:\n{content}")
                } else {
                    (*content).to_owned()
                };
                let mut packet =
                    fixture_message_kind(from, "self", &body, 100 + i as u64, 1, *kind);
                packet.extend(p::bytes(10, meta.as_bytes()));
                (5, packet)
            })
            .collect();
        let packet = pack_sync(&commands, 1, 0).unwrap();
        let projected: Value =
            serde_json::from_slice(&decode_page(&packet, &[], "self").unwrap()).unwrap();
        let rows = projected["messages"].as_array().unwrap();
        assert_eq!(rows.len(), cases.len());
        for (row, (_, _, _, _, field, expected)) in rows.iter().zip(cases) {
            assert!(row[field].is_object(), "{field}");
            if expected {
                assert_eq!(row["mentionIDs"], json!(["notify@all", "self"]));
                assert_eq!(row["groupSenderID"], "member");
            } else {
                assert!(row.get("mentionIDs").is_none());
            }
        }
    }

    #[test]
    fn prior_terminal_demo_cursor_can_refresh_only_the_new_cards() {
        let prior_packet = pack_sync(&[], 9, 0).unwrap();
        let decoded: Value =
            serde_json::from_slice(&decode_page(&prior_packet, &[], DEMO_ACCOUNT).unwrap())
                .unwrap();
        let prior: Vec<u8> = serde_json::from_value(decoded["cursor"].clone()).unwrap();
        let (next, cursor) = read_page(&prior);
        assert_eq!(next["messages"].as_array().unwrap().len(), 2);
        assert_eq!(next["messages"][0]["id"], "1017");
        assert_eq!(next["messages"][1]["id"], "1018");
        assert_eq!(read_page(&cursor).0["messages"], json!([]));
    }

    #[test]
    fn link_cards_project_safe_metadata_without_emitting_thumbnails() {
        let link = include_str!("../../../../Fixtures/shared-link.xml");
        let unsafe_link = "<msg><appmsg><type>5</type><title>Read this</title><url>https://real.invalid@other.invalid/</url></appmsg></msg>";
        let channels = "<msg><appmsg><type>51</type><title>Upgrade</title><url>https://ignored.invalid</url><finderFeed><desc>Post metadata</desc><nickname>Publisher</nickname><mediaList><media><videoPlayDuration>19</videoPlayDuration></media></mediaList></finderFeed></appmsg></msg>";
        let packet = pack_sync(
            &[
                (
                    5,
                    fixture_message_kind("peer", DEMO_ACCOUNT, link, 31, 10, 49),
                ),
                (
                    5,
                    fixture_message_kind("peer", DEMO_ACCOUNT, unsafe_link, 32, 10, 49),
                ),
                (
                    5,
                    fixture_message_kind("peer", DEMO_ACCOUNT, channels, 33, 10, 49),
                ),
            ],
            1,
            0,
        )
        .unwrap();
        let result = decode_page(&packet, &[], DEMO_ACCOUNT).unwrap();
        let value: Value = serde_json::from_slice(&result).unwrap();
        assert_eq!(
            value["messages"][0]["attachedLink"]["title"],
            "Title & preview"
        );
        assert_eq!(
            value["messages"][0]["attachedLink"]["url"],
            "https://example.invalid/article?a=1&b=2"
        );
        assert_eq!(value["messages"][1]["attachedLink"]["title"], "Read this");
        assert_eq!(value["messages"][1]["attachedLink"]["url"], Value::Null);
        let post = &value["messages"][2]["attachedLink"];
        assert_eq!(post["kind"], "channels");
        assert_eq!(post["durationSeconds"], 19);
        assert_eq!(post["url"], Value::Null);
        assert_eq!(post["summary"], "Post metadata");
        assert_eq!(value["deferred"].as_array().unwrap().len(), 1);
        assert!(!String::from_utf8(result)
            .unwrap()
            .contains("private-signature"));
    }

    #[test]
    fn sync_projection_large_page_is_whole_or_rejected() {
        let page = |count| wire::SyncBatch {
            code: 0,
            flags: 0,
            cursor: vec![],
            continuation: false,
            commands: (1..=count)
                .map(|id| wire::SyncCommand {
                    id: 5,
                    payload: fixture_message("friend", "self", "test", id, 100),
                })
                .collect(),
        };
        for count in [256, 257, 1024] {
            let bytes = project_batch_with_calls(page(count), "self", |_| vec![]).unwrap();
            let view: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(view["messages"].as_array().unwrap().len(), count as usize);
            assert_eq!(view["messages"][count as usize - 1]["id"], count.to_string());
        }
        assert_eq!(
            project_batch_with_calls(page(1025), "self", |_| vec![]).unwrap_err(),
            "sync_count"
        );
        let mut oversized = page(257);
        oversized.commands[0].payload = vec![0; LARGE_PAGE_BYTES];
        assert_eq!(
            project_batch_with_calls(oversized, "self", |_| vec![]).unwrap_err(),
            "sync_size"
        );
    }

    #[test]
    fn sync_projection_keeps_omitted_defaults_but_rejects_untrusted_envelopes() {
        let missing = |to: &str, kind| {
            let mut raw = fixture_message_kind("friend", to, "body", 2, 10, kind);
            let empty = p::bytes(8, &p::buffer(&[]));
            let pos = raw.windows(empty.len()).position(|w| w == empty).unwrap();
            raw.drain(pos..pos + empty.len());
            raw
        };
        let check = |payload| {
            let packet = pack_sync(
                &[
                    (5, fixture_message("friend", "self", "first", 1, 9)),
                    (5, payload),
                    (5, fixture_message("friend", "self", "last", 3, 11)),
                ],
                1,
                0,
            )
            .unwrap();
            project_batch_with_calls(wire::decode_sync(&packet, &[]).unwrap(), "self", |_| vec![])
        };
        let raw = missing("self", 1);
        let view: Value = serde_json::from_slice(&check(raw.clone()).unwrap()).unwrap();
        assert_eq!(view["messages"].as_array().unwrap().len(), 2);
        assert_eq!(view["deferred"], json!([{"kind":5, "payload":raw}]));
        assert_eq!(check(vec![0xff]).unwrap_err(), "sync_add");
        assert_eq!(check(missing("other", 1)).unwrap_err(), "sync_recipient");
        assert_eq!(check(missing("self", 10002)).unwrap_err(), "sync_add");
        let mut corrupt = missing("self", 1);
        corrupt.extend(p::bytes(8, &p::uint(1, 10)));
        assert_eq!(check(corrupt).unwrap_err(), "sync_add");
        assert_eq!(
            check(fixture_message("room@chatroom", "other", "body", 2, 10)).unwrap_err(),
            "sync_recipient"
        );
    }

    #[test]
    fn rejects_malformed_or_foreign_pages_without_exporting_rows() {
        let foreign = fixture_message("foreign@chatroom", "other", "test", 11, 10);
        let packet = pack_sync(&[(5, foreign)], 1, 0).unwrap();
        assert!(decode_page(&packet, &[], DEMO_ACCOUNT).is_none());
        assert!(decode_page(&fixture_packet(&[]).unwrap(), &[255], DEMO_ACCOUNT).is_none());
        assert!(decode_page(&[128], &[], DEMO_ACCOUNT).is_none());
        assert!(decode_page(&vec![0; MAX_PACKET + 1], &[], DEMO_ACCOUNT).is_none());
    }

    #[test]
    fn ffi_query_and_short_buffer_do_not_write() {
        let packet = fixture_packet(&[]).unwrap();
        let mut short = [0xa5; 8];
        let run = |out, size| unsafe {
            xm_decode_sync_json(
                packet.as_ptr(),
                packet.len(),
                std::ptr::null(),
                0,
                DEMO_ACCOUNT.as_ptr(),
                DEMO_ACCOUNT.len(),
                out,
                size,
            )
        };
        let size = run(std::ptr::null_mut(), 0);
        assert!(size > 8);
        assert_eq!(run(short.as_mut_ptr(), short.len()), size);
        assert_eq!(short, [0xa5; 8]);
        let mut full = vec![0; size];
        assert_eq!(run(full.as_mut_ptr(), full.len()), size);
        assert_eq!(full, decode_page(&packet, &[], DEMO_ACCOUNT).unwrap());
    }
}
