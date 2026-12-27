//! Category 1 REA-verified WeChat 8.0.81 protocol adapters:
//! Finder interactions/stream, TextStatus social, Emoji store & recommend, Ting advanced,
//! RingBack, ChatRoom extra, Msg remind & batch revoke, Contact deep remark,
//! SNS tags/WithTa/BGM, Fav star, WeRun extended, Receipt addresses, Privacy/Display switches,
//! and Light tools (language detect, keyboard suggest, redpacket covers).

use anyhow::{ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use wechat_ext_rpc::{ExtensionRpcSession, ExtensionService};
use wechat_protocol::{protobuf as p, AccountState, MAX_MESSAGE_BYTES};

use crate::pb_helpers::{
    base_req_for, boolean, build_oplog_request, call_cgi_ios_first, call_cgi_with_ios_fallback,
    check_base_response, decode_oplog_response_checked, decode_sk_or_utf8, float, opt_bytes,
    opt_i32, opt_str, opt_u32, opt_u64, repeated_bytes, sk_string,
};

// ============================================================================
// Verified WeChat 8.0.81 CGI & OpLog CmdId Constants
// ============================================================================

// 1. Finder Extended
pub const FINDER_STREAM_CGI: u16 = 3901;
pub const FINDER_STREAM_PATH: &str = "/cgi-bin/micromsg-bin/finderstream";
pub const FINDER_LIKE_CGI: u16 = 3710;
pub const FINDER_LIKE_PATH: &str = "/cgi-bin/micromsg-bin/finderlike";
pub const FINDER_COMMENT_CGI: u16 = 3906;
pub const FINDER_COMMENT_PATH: &str = "/cgi-bin/micromsg-bin/findercomment";
pub const FINDER_FOLLOW_CGI: u16 = 3867;
pub const FINDER_FOLLOW_PATH: &str = "/cgi-bin/micromsg-bin/finderfollow";
pub const FINDER_FOLLOW_LIST_CGI: u16 = 713;
pub const FINDER_FOLLOW_LIST_PATH: &str = "/cgi-bin/micromsg-bin/findergetfollowlist";
pub const FINDER_LIKED_LIST_CGI: u16 = 3965;
pub const FINDER_LIKED_LIST_PATH: &str = "/cgi-bin/micromsg-bin/findergetlikedlist";
pub const FINDER_HISTORY_CGI: u16 = 3814;
pub const FINDER_HISTORY_PATH: &str = "/cgi-bin/micromsg-bin/findergethistory";
pub const FINDER_TOPIC_LIST_CGI: u16 = 817;
pub const FINDER_TOPIC_LIST_PATH: &str = "/cgi-bin/micromsg-bin/findergettopiclist";

// 2. TextStatus Social
pub const TEXT_STATUS_LIKE_CGI: u16 = 4099;
pub const TEXT_STATUS_LIKE_PATH: &str = "/cgi-bin/micromsg-bin/textstatuslike";
pub const TEXT_STATUS_SELF_LIKEDS_CGI: u16 = 6621;
pub const TEXT_STATUS_SELF_LIKEDS_PATH: &str = "/cgi-bin/micromsg-bin/textstatusgetselflikeds";
pub const TEXT_STATUS_SELF_INFO_CGI: u16 = 5215;
pub const TEXT_STATUS_SELF_INFO_PATH: &str = "/cgi-bin/micromsg-bin/textstatusgetselfinfo";

// 3. Emoji Store & Recommend
pub const RECOMMEND_PANEL_EMOJI_CGI: u16 = 3793;
pub const RECOMMEND_PANEL_EMOJI_PATH: &str = "/cgi-bin/micromsg-bin/mmrecommendpanelemoji";
pub const GET_EMOTION_LIST_CGI: u16 = 411;
pub const GET_EMOTION_LIST_PATH: &str = "/cgi-bin/micromsg-bin/getemotionlist";
pub const GET_EMOTION_DETAIL_CGI: u16 = 412;
pub const GET_EMOTION_DETAIL_PATH: &str = "/cgi-bin/micromsg-bin/getemotiondetail";

// 4. Ting Advanced
pub const TING_CREATE_ALBUM_CGI: u16 = 10670;
pub const TING_CREATE_ALBUM_PATH: &str = "/cgi-bin/mmlistenappsvr/createalbum";
pub const TING_UPDATE_ALBUM_CGI: u16 = 11035;
pub const TING_UPDATE_ALBUM_PATH: &str = "/cgi-bin/mmlistenappsvr/updatealbum";
pub const TING_COMMENT_POST_CGI: u16 = 11268;
pub const TING_COMMENT_POST_PATH: &str = "/cgi-bin/mmlistenappsvr/listencomment";
pub const TING_COMMENT_INFO_CGI: u16 = 8141;
pub const TING_COMMENT_INFO_PATH: &str = "/cgi-bin/mmlistenappsvr/listencommentinfo";
pub const TING_STAR_CGI: u16 = 11910;
pub const TING_STAR_PATH: &str = "/cgi-bin/mmlistenappsvr/listenstar";
pub const TING_TAG_DISCOVER_CGI: u16 = 10197;
pub const TING_TAG_DISCOVER_PATH: &str = "/cgi-bin/mmlistenappsvr/listentagdiscover";
pub const TING_MP_DISCOVER_CGI: u16 = 4577;
pub const TING_MP_DISCOVER_PATH: &str = "/cgi-bin/mmlistenappsvr/listenmpdiscover";

// 5. RingBack (来电铃声)
pub const GET_RECOMMEND_RINGBACK_CGI: u16 = 4215;
pub const GET_RECOMMEND_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/getrecommendringback";
pub const SEARCH_RINGBACK_CGI: u16 = 6442;
pub const SEARCH_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/searchringback";
pub const GET_MY_RINGBACK_CGI: u16 = 5830;
pub const GET_MY_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/getmyringback";
pub const GET_ALL_FRIEND_RINGBACK_CGI: u16 = 497;
pub const GET_ALL_FRIEND_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/getallfriendringback";
pub const GET_HISTORY_RINGBACK_CGI: u16 = 7043;
pub const GET_HISTORY_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/gethistoryringback";
pub const SET_RINGBACK_CGI: u16 = 5279;
pub const SET_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/setringback";
pub const DELETE_HISTORY_RINGBACK_CGI: u16 = 9240;
pub const DELETE_HISTORY_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/deletehistoryringback";
pub const CLEAR_ALL_HISTORY_RINGBACK_CGI: u16 = 11190;
pub const CLEAR_ALL_HISTORY_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/clearallhistoryringback";
pub const GET_RINGBACK_DETAIL_CGI: u16 = 6296;
pub const GET_RINGBACK_DETAIL_PATH: &str = "/cgi-bin/micromsg-bin/getringbackdetail";
pub const GET_FRIEND_RINGBACK_CGI: u16 = 6619;
pub const GET_FRIEND_RINGBACK_PATH: &str = "/cgi-bin/micromsg-bin/getfriendringback";

// 6. ChatRoom Extra
pub const GET_CHATROOM_DETAIL_CGI: u16 = 223;
pub const GET_CHATROOM_DETAIL_PATH: &str = "/cgi-bin/micromsg-bin/getchatroominfodetail";
pub const ROOM_TOOLS_ALTER_TODO_CGI: u16 = 3618;
pub const ROOM_TOOLS_ALTER_TODO_PATH: &str = "/cgi-bin/micromsg-bin/roomtoolsaltertodo";
pub const ROOM_TOOLS_REPLY_TODO_CGI: u16 = 3854;
pub const ROOM_TOOLS_REPLY_TODO_PATH: &str = "/cgi-bin/micromsg-bin/roomtoolsreplytodo";
pub const ALTER_WATCH_MEMBERS_CGI: u16 = 447;
pub const ALTER_WATCH_MEMBERS_PATH: &str = "/cgi-bin/micromsg-bin/alterchatroomwatchmembers";
pub const APPROVE_CHATROOM_MEMBER_CGI: u16 = 774;
pub const APPROVE_CHATROOM_MEMBER_PATH: &str = "/cgi-bin/micromsg-bin/approveaddchatroommember";
pub const REVOKE_CHATROOM_QRCODE_CGI: u16 = 700;
pub const REVOKE_CHATROOM_QRCODE_PATH: &str = "/cgi-bin/micromsg-bin/revokechatroomqrcode";
pub const MOD_ONLY_ADMIN_TOPIC_CMD_ID: u32 = 76;

// 7. Msg Remind (clear only; set/list/batch_revoke delegate to upstream wechat_protocol)
pub const CLEAR_REMIND_CGI: u16 = 7295;
pub const CLEAR_REMIND_PATH: &str = "/cgi-bin/micromsg-bin/clearremind";

// 8. Contact Deep Remark (multi-phone oplog only; desc/card_img delegate to upstream wechat_protocol)
pub const OPLOG_CGI: u16 = 681;
pub const OPLOG_PATH: &str = "/cgi-bin/micromsg-bin/oplog";
pub const MOD_PHONE_NUM_LIST_CMD_ID: u32 = 60;

// 9. SNS Extended
pub const SNS_TAG_LIST_CGI: u16 = 292;
pub const SNS_TAG_LIST_PATH: &str = "/cgi-bin/micromsg-bin/mmsnstaglist";
pub const SNS_TAG_OPTION_CGI: u16 = 290;
pub const SNS_TAG_OPTION_PATH: &str = "/cgi-bin/micromsg-bin/mmsnstagoption";
pub const SNS_TAG_MEMBER_OPTION_CGI: u16 = 291;
pub const SNS_TAG_MEMBER_OPTION_PATH: &str = "/cgi-bin/micromsg-bin/mmsnstagmemberoption";
pub const SNS_OBJECT_OP_CGI: u16 = 218;
pub const SNS_OBJECT_OP_PATH: &str = "/cgi-bin/micromsg-bin/mmsnsobjectop";
pub const SNS_WITH_TA_PAGE_CGI: u16 = 6843;
pub const SNS_WITH_TA_PAGE_PATH: &str = "/cgi-bin/micromsg-bin/mmsnswithtapage";
pub const SNS_BGM_SEARCH_CGI: u16 = 11030;
pub const SNS_BGM_SEARCH_PATH: &str = "/cgi-bin/micromsg-bin/mmsnsbgmsearch";
pub const MOD_USER_IMG_CMD_ID: u32 = 35;

// 16. MassSend, ForcePush, FacingChatRoom, Radar, MobileContacts, FavInfo, SubscribeMsg, InvoiceTitle
pub const MASS_SEND_CGI: u16 = 193;
pub const MASS_SEND_PATH: &str = "/cgi-bin/micromsg-bin/masssend";
pub const GET_FORCE_PUSH_CGI: u16 = 691;
pub const GET_FORCE_PUSH_PATH: &str = "/cgi-bin/micromsg-bin/getforcepush";
pub const ADD_FORCE_PUSH_CMD_ID: u32 = 213;
pub const DEL_FORCE_PUSH_CMD_ID: u32 = 214;
pub const FACING_CREATE_CHATROOM_CGI: u16 = 653;
pub const FACING_CREATE_CHATROOM_PATH: &str = "/cgi-bin/micromsg-bin/mmfacingcreatechatroom";
pub const RADAR_SEARCH_CGI: u16 = 425;
pub const RADAR_SEARCH_PATH: &str = "/cgi-bin/micromsg-bin/mmradarsearch";
pub const UPLOAD_MCONTACT_CGI: u16 = 133;
pub const UPLOAD_MCONTACT_PATH: &str = "/cgi-bin/micromsg-bin/uploadmcontact";
pub const GET_MFRIEND_CGI: u16 = 142;
pub const GET_MFRIEND_PATH: &str = "/cgi-bin/micromsg-bin/getmfriend";
pub const LIST_MFRIEND_CGI: u16 = 431;
pub const LIST_MFRIEND_PATH: &str = "/cgi-bin/micromsg-bin/listmfriend";
pub const GET_FAV_INFO_CGI: u16 = 438;
pub const GET_FAV_INFO_PATH: &str = "/cgi-bin/micromsg-bin/getfavinfo";
pub const SUBSCRIBE_MSG_CGI: u16 = 2920;
pub const SUBSCRIBE_MSG_PATH: &str = "/cgi-bin/mmbiz-bin/bizattr/subscribemsg";
pub const AUTOFILL_GET_CGI: u16 = 1191;
pub const AUTOFILL_GET_PATH: &str = "/cgi-bin/mmbiz-bin/wxaapp/autofill/getinfo";
pub const AUTOFILL_SAVE_CGI: u16 = 1180;
pub const AUTOFILL_SAVE_PATH: &str = "/cgi-bin/mmbiz-bin/wxaapp/autofill/saveinfo";
pub const AUTOFILL_DELETE_CGI: u16 = 1194;
pub const AUTOFILL_DELETE_PATH: &str = "/cgi-bin/mmbiz-bin/wxaapp/autofill/deleteinfo";

// 11. WeRun Extended
pub const WERUN_HISTORY_CGI: u16 = 4835;
pub const WERUN_HISTORY_PATH: &str = "/cgi-bin/mmbiz-bin/rank/getsportrecordhistory";
pub const WERUN_UPDATE_COVER_CGI: u16 = 1040;
pub const WERUN_UPDATE_COVER_PATH: &str = "/cgi-bin/mmbiz-bin/rank/updatecover";
pub const WERUN_RANK_SETTING_CGI: u16 = 1044;
pub const WERUN_RANK_SETTING_PATH: &str = "/cgi-bin/mmbiz-bin/rank/updateranksetting";
pub const WERUN_FOLLOWERS_CGI: u16 = 1758;
pub const WERUN_FOLLOWERS_PATH: &str = "/cgi-bin/mmoc-bin/hardware/getwerunfollowerlist";
pub const WERUN_ADD_FOLLOW_CGI: u16 = 1777;
pub const WERUN_ADD_FOLLOW_PATH: &str = "/cgi-bin/mmoc-bin/hardware/addfollow";
pub const WERUN_DEL_FOLLOW_CGI: u16 = 1792;
pub const WERUN_DEL_FOLLOW_PATH: &str = "/cgi-bin/mmoc-bin/hardware/delfollow";
pub const WERUN_STEP_LIST_CGI: u16 = 1734;
pub const WERUN_STEP_LIST_PATH: &str = "/cgi-bin/mmoc-bin/hardware/getsteplist";
pub const WERUN_UPLOAD_STEP_CGI: u16 = 1261;
pub const WERUN_UPLOAD_STEP_PATH: &str = "/cgi-bin/mmoc-bin/hardware/uploaddevicestep";

// 12. Receipt Address
pub const RCPT_QUERY_CGI: u16 = 417;
pub const RCPT_QUERY_PATH: &str = "/cgi-bin/micromsg-bin/rcptinfoquery";
pub const RCPT_ADD_CGI: u16 = 415;
pub const RCPT_ADD_PATH: &str = "/cgi-bin/micromsg-bin/rcptinfoadd";
pub const RCPT_UPDATE_CGI: u16 = 418;
pub const RCPT_UPDATE_PATH: &str = "/cgi-bin/micromsg-bin/rcptinfoupdate";
pub const RCPT_REMOVE_CGI: u16 = 416;
pub const RCPT_REMOVE_PATH: &str = "/cgi-bin/micromsg-bin/rcptinforemove";
pub const RCPT_ANALYSE_CGI: u16 = 6663;
pub const RCPT_ANALYSE_PATH: &str = "/cgi-bin/micromsg-bin/analysercptinfo";

// 13. Privacy & Display Switches
pub const MOD_DISTURB_SETTING_CMD_ID: u32 = 31;
pub const MOD_PLUGIN_INSTALL_CMD_ID: u32 = 39;
pub const MOD_SNS_USER_INFO_CMD_ID: u32 = 51;
pub const MOD_DISCOVERY_CTRL_CMD_ID: u32 = 75;
pub const MOD_FUNCTION_SWITCH_CMD_ID: u32 = 23;
pub const MOD_SNS_BLACKLIST_CMD_ID: u32 = 52;
pub const MOD_SNS_NOT_INTEREST_CMD_ID: u32 = 65;
pub const MOD_SOCIAL_BLACKLIST_CMD_ID: u32 = 72;
pub const GENERAL_SET_CGI: u16 = 177;
pub const GENERAL_SET_PATH: &str = "/cgi-bin/micromsg-bin/generalset";

// 14. Light Tools & Web/Article Helpers (lang_detect delegates to upstream wechat_protocol)
pub const WEB_TRANSLATION_H5_CGI: u16 = 4653;
pub const WEB_TRANSLATION_H5_PATH: &str = "/cgi-bin/spr-bin/webtranslationh5";
pub const BIZ_LISTEN_AUDIO_INIT_CGI: u16 = 23050;
pub const BIZ_LISTEN_AUDIO_INIT_PATH: &str = "/cgi-bin/mmbizlistenappsvr/bizlistenaudioinit";
pub const BIZ_LISTEN_ASR_CGI: u16 = 27343;
pub const BIZ_LISTEN_ASR_PATH: &str = "/cgi-bin/mmbizlistenappsvr/bizlistengetasrparagraph";
pub const KEYBOARD_SUG_CGI: u16 = 4591;
pub const KEYBOARD_SUG_PATH: &str = "/cgi-bin/mmsearch-bin/keyboardsug";
pub const MY_REDPACKET_COVER_CGI: u16 = 8946;
pub const MY_REDPACKET_COVER_PATH: &str = "/cgi-bin/micromsg-bin/finderfetchmyredpacketcover";

// ============================================================================
// Common Helpers
// ============================================================================

async fn call_cat1_cgi<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    cgi: u16,
    path: &'static str,
    with_base_req: bool,
    base_resp_tag: Option<u32>,
    build_fields: impl Fn(&AccountState, bool) -> Result<Vec<Vec<u8>>> + Send + Sync,
    before_submit: F,
) -> Result<Vec<p::Field>> {
    call_cat1_cgi_codes(rpc, cgi, path, with_base_req, base_resp_tag, &[0], build_fields, before_submit)
        .await
}

/// Like [`call_cat1_cgi`] but accepts the given `BaseResponse.Ret` codes as success
/// (e.g. `0 | 2 | 3` for paged emoji lists) and prefers the iOS profile first.
async fn call_cat1_cgi_codes<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    cgi: u16,
    path: &'static str,
    with_base_req: bool,
    base_resp_tag: Option<u32>,
    allowed: &'static [i32],
    build_fields: impl Fn(&AccountState, bool) -> Result<Vec<Vec<u8>>> + Send + Sync,
    before_submit: F,
) -> Result<Vec<p::Field>> {
    call_cgi_ios_first(
        rpc,
        |state, ios| {
            let mut fields = Vec::new();
            if with_base_req {
                fields.push(p::bytes(1, &base_req_for(state, ios)?));
            }
            fields.extend(build_fields(state, ios)?);
            Ok((cgi, Cow::Borrowed(path), p::message(&fields)?))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "cat1_response_too_large");
            let f = p::decode(raw)?;
            if let Some(tag) = base_resp_tag {
                check_base_response_codes(&f, tag, allowed)?;
            }
            Ok(f)
        },
        before_submit,
    )
    .await
}

fn base_ret_at(fields: &[p::Field], tag: u32) -> Option<i32> {
    let br = p::optional_data(fields, tag).ok()??;
    let brf = p::decode(br).ok()?;
    Some(opt_i32(&brf, 1).ok().flatten().unwrap_or(0))
}

fn check_base_response_codes(fields: &[p::Field], tag: u32, allowed: &[i32]) -> Result<()> {
    if let Some(ret) = base_ret_at(fields, tag) {
        if allowed.contains(&ret) {
            return Ok(());
        }
    }
    check_base_response_at(fields, tag)
}

fn check_base_response_at(fields: &[p::Field], tag: u32) -> Result<()> {
    if tag == 1 {
        return check_base_response(ExtensionService::Ecosystem, fields);
    }
    if let Some(br_bytes) = p::optional_data(fields, tag)? {
        let br = p::decode(br_bytes)?;
        let ret = opt_i32(&br, 1)?.unwrap_or(0);
        if ret != 0 {
            let msg = p::optional_data(&br, 2)?
                .and_then(|b| p::decode(b).ok())
                .and_then(|sf| opt_str(&sf, 1).ok().flatten())
                .unwrap_or_default();
            let err = wechat_ext_rpc::ExtensionServiceRejected {
                service: ExtensionService::Ecosystem,
                code: ret,
            };
            if msg.is_empty() {
                return Err(anyhow::Error::new(err));
            }
            return Err(anyhow::Error::new(err).context(msg));
        }
    }
    Ok(())
}

async fn send_oplog_raw<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    cmd_id: u32,
    cmd_buf: Vec<u8>,
    before_submit: F,
) -> Result<()> {
    call_cgi_with_ios_fallback(
        rpc,
        move |_, _| {
            let body = build_oplog_request(cmd_id, &cmd_buf)?;
            Ok((OPLOG_CGI, Cow::Borrowed(OPLOG_PATH), body))
        },
        |_, raw| decode_oplog_response_checked(ExtensionService::Ecosystem, raw),
        before_submit,
    )
    .await
}

// ============================================================================
// 1. Finder Extended (视频号推荐流/点赞/评论/关注/列表)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderExtFeed {
    pub object_id: String,
    pub nonce_id: String,
    pub username: String,
    pub nickname: String,
    pub description: String,
    pub cover_url: Option<String>,
    pub media_url: Option<String>,
    pub like_count: u32,
    pub comment_count: u32,
    pub liked_by_me: bool,
    #[serde(default)]
    pub decode_key: Option<String>,
    #[serde(default)]
    pub duration_secs: u32,
    #[serde(default)]
    pub fav_count: u32,
    #[serde(default)]
    pub fav_by_me: bool,
    #[serde(default)]
    pub forward_count: u32,
    #[serde(default)]
    pub avatar_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderExtAuthor {
    pub username: String,
    pub nickname: String,
    pub head_url: Option<String>,
    pub signature: String,
    pub followed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderExtReply {
    pub feeds: Vec<FinderExtFeed>,
    pub authors: Vec<FinderExtAuthor>,
    pub liked: Option<bool>,
    pub followed: Option<bool>,
    pub comment_id: Option<String>,
    pub has_more: bool,
    pub last_buffer_base64: Option<String>,
}

fn decode_finder_ext_object(ob: &[u8]) -> Option<FinderExtFeed> {
    let of = p::decode(ob).ok()?;
    let id = opt_u64(&of, 1).ok().flatten().unwrap_or(0);
    let nickname = crate::ecosystem_ext::clean_search_html(
        &opt_str(&of, 2).ok().flatten().unwrap_or_default(),
    );
    let username = opt_str(&of, 3).ok().flatten().unwrap_or_default();
    let desc_f = p::optional_data(&of, 4).ok().flatten().and_then(|b| p::decode(b).ok());
    let description = crate::ecosystem_ext::clean_search_html(
        &desc_f
            .as_ref()
            .and_then(|d| opt_str(d, 1).ok().flatten())
            .unwrap_or_default(),
    );
    let mut media_url = None;
    let mut cover_url = None;
    let mut decode_key = None;
    let mut duration_secs = 0u32;
    if let Some(ref df) = desc_f {
        for mb in repeated_bytes(df, 2) {
            if let Ok(mf) = p::decode(mb) {
                if media_url.is_none() {
                    if let Some(u) = opt_str(&mf, 1).ok().flatten().filter(|s| !s.is_empty()) {
                        let tok = opt_str(&mf, 13).ok().flatten().unwrap_or_default();
                        media_url = Some(crate::ecosystem_ext::join_finder_token(&u, &tok));
                        decode_key = opt_str(&mf, 12).ok().flatten().filter(|s| !s.is_empty() && s != "0");
                        duration_secs = opt_u32(&mf, 4).ok().flatten().unwrap_or(0);
                    }
                }
                if cover_url.is_none() {
                    if let Some(c) = opt_str(&mf, 11).ok().flatten().filter(|s| !s.is_empty()) {
                        let tok = opt_str(&mf, 15).ok().flatten().unwrap_or_default();
                        cover_url = Some(crate::ecosystem_ext::join_finder_token(&c, &tok));
                    } else if let Some(c) = opt_str(&mf, 2).ok().flatten().filter(|s| !s.is_empty()) {
                        let tok = opt_str(&mf, 14).ok().flatten().unwrap_or_default();
                        cover_url = Some(crate::ecosystem_ext::join_finder_token(&c, &tok));
                    }
                }
            }
        }
    }
    Some(FinderExtFeed {
        object_id: id.to_string(),
        nonce_id: opt_str(&of, 25).ok().flatten().unwrap_or_default(),
        username,
        nickname,
        description,
        cover_url,
        media_url,
        like_count: opt_u32(&of, 14).ok().flatten().unwrap_or(0),
        comment_count: opt_u32(&of, 15).ok().flatten().unwrap_or(0),
        liked_by_me: opt_u32(&of, 6).ok().flatten().unwrap_or(0) != 0,
        decode_key,
        duration_secs,
        fav_count: opt_u32(&of, 38).ok().flatten().unwrap_or(0),
        fav_by_me: opt_u32(&of, 39).ok().flatten().unwrap_or(0) != 0,
        forward_count: opt_u32(&of, 9).ok().flatten().unwrap_or(0),
        avatar_url: p::optional_data(&of, 10)
            .ok()
            .flatten()
            .and_then(|b| p::decode(b).ok())
            .and_then(|cf| opt_str(&cf, 3).ok().flatten())
            .filter(|s| !s.is_empty()),
    })
}

pub fn decode_finder_stream_resp(raw: &[u8], object_tag: u32, buf_tag: u32, cont_tag: u32) -> Result<FinderExtReply> {
    let f = p::decode(raw)?;
    let mut feeds = Vec::new();
    for ob in repeated_bytes(&f, object_tag) {
        if let Some(feed) = decode_finder_ext_object(ob) {
            feeds.push(feed);
        }
    }
    let last_buffer_base64 = opt_bytes(&f, buf_tag)?
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    let has_more = opt_u32(&f, cont_tag)?.unwrap_or(0) != 0;
    Ok(FinderExtReply {
        feeds,
        authors: Vec::new(),
        liked: None,
        followed: None,
        comment_id: None,
        has_more,
        last_buffer_base64,
    })
}

#[derive(Debug, Clone, Default)]
pub struct FinderExtInput<'a> {
    pub op: &'a str,
    pub object_id: Option<u64>,
    pub nonce_id: Option<&'a str>,
    pub username: Option<&'a str>,
    pub content: Option<&'a str>,
    pub topic: Option<&'a str>,
    pub tab_type: u32,
    pub cancel: bool,
    pub last_buffer_base64: Option<&'a str>,
}

pub async fn finder_ext_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    input: FinderExtInput<'_>,
    before_submit: F,
) -> Result<FinderExtReply> {
    let last_buf = match input.last_buffer_base64 {
        Some(b) if !b.trim().is_empty() => Some(STANDARD.decode(b.trim())?),
        _ => None,
    };
    let nonce = input.nonce_id.unwrap_or("").trim().to_owned();
    let uname = input.username.unwrap_or("").trim().to_owned();
    let content = input.content.unwrap_or("").trim().to_owned();
    let topic = input.topic.unwrap_or("").trim().to_owned();

    match input.op {
        "stream" => {
            let tab = input.tab_type;
            let lb = last_buf.clone();
            let f = call_cat1_cgi(
                rpc,
                FINDER_STREAM_CGI,
                FINDER_STREAM_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::uint(5, if lb.is_some() { 2 } else { 0 }),
                        p::bytes(6, &cat1_finder_base_req()?),
                        p::uint(13, u64::from(tab)),
                    ];
                    if let Some(ref b) = lb {
                        out.push(p::bytes(3, b));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let raw = p::message(&[])?;
            let _ = raw;
            let mut feeds = Vec::new();
            for ob in repeated_bytes(&f, 2) {
                if let Some(feed) = decode_finder_ext_object(ob) {
                    feeds.push(feed);
                }
            }
            Ok(FinderExtReply {
                feeds,
                authors: Vec::new(),
                liked: None,
                followed: None,
                comment_id: None,
                has_more: opt_u32(&f, 24)?.unwrap_or(0) != 0,
                last_buffer_base64: opt_bytes(&f, 3)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b)),
            })
        }
        "like" => {
            let oid = input.object_id.ok_or_else(|| anyhow::anyhow!("missing_object_id"))?;
            let cancel = input.cancel;
            let _ = call_cat1_cgi(
                rpc,
                FINDER_LIKE_CGI,
                FINDER_LIKE_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::uint(2, oid),
                        p::uint(4, if cancel { 2 } else { 1 }),
                        p::uint(8, 1),
                        p::bytes(10, &cat1_finder_base_req()?),
                    ];
                    if !nonce.is_empty() {
                        out.push(p::bytes(9, nonce.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(FinderExtReply {
                feeds: Vec::new(),
                authors: Vec::new(),
                liked: Some(!cancel),
                followed: None,
                comment_id: None,
                has_more: false,
                last_buffer_base64: None,
            })
        }
        "comment_post" => {
            let oid = input.object_id.ok_or_else(|| anyhow::anyhow!("missing_object_id"))?;
            ensure!(!content.is_empty(), "empty_comment");
            let cid_client = format!("c_{oid}_{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0));
            let f = call_cat1_cgi(
                rpc,
                FINDER_COMMENT_CGI,
                FINDER_COMMENT_PATH,
                true,
                Some(1),
                move |state, _| {
                    let mut out = vec![
                        p::bytes(2, state.own_username.as_bytes()),
                        p::uint(3, oid),
                        p::bytes(4, content.as_bytes()),
                        p::uint(8, 1),
                        p::bytes(9, cid_client.as_bytes()),
                        p::uint(11, 1),
                        p::bytes(13, &cat1_finder_base_req()?),
                    ];
                    if !nonce.is_empty() {
                        out.push(p::bytes(12, nonce.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let comment_id = opt_u64(&f, 2)?.map(|v| v.to_string());
            Ok(FinderExtReply {
                feeds: Vec::new(),
                authors: Vec::new(),
                liked: None,
                followed: None,
                comment_id,
                has_more: false,
                last_buffer_base64: None,
            })
        }
        "follow" => {
            ensure!(!uname.is_empty(), "missing_username");
            let oid = input.object_id.unwrap_or(0);
            let cancel = input.cancel;
            let _ = call_cat1_cgi(
                rpc,
                FINDER_FOLLOW_CGI,
                FINDER_FOLLOW_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::bytes(2, uname.as_bytes()),
                        p::uint(3, if cancel { 2 } else { 1 }),
                        p::uint(11, 1),
                        p::bytes(7, &cat1_finder_base_req()?),
                    ];
                    if oid != 0 {
                        out.push(p::uint(4, oid));
                    }
                    if !nonce.is_empty() {
                        out.push(p::bytes(6, nonce.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(FinderExtReply {
                feeds: Vec::new(),
                authors: Vec::new(),
                liked: None,
                followed: Some(!cancel),
                comment_id: None,
                has_more: false,
                last_buffer_base64: None,
            })
        }
        "follow_list" => {
            let lb = last_buf.clone();
            let f = call_cat1_cgi(
                rpc,
                FINDER_FOLLOW_LIST_CGI,
                FINDER_FOLLOW_LIST_PATH,
                true,
                Some(1),
                move |state, _| {
                    let mut out = vec![
                        p::bytes(3, state.own_username.as_bytes()),
                        p::bytes(4, &cat1_finder_base_req()?),
                    ];
                    if let Some(ref b) = lb {
                        out.push(p::bytes(2, b));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut authors = Vec::new();
            for cb in repeated_bytes(&f, 2) {
                if let Ok(cf) = p::decode(cb) {
                    let username = opt_str(&cf, 1)?.unwrap_or_default();
                    let nickname = opt_str(&cf, 2)?.unwrap_or_default();
                    if !username.is_empty() || !nickname.is_empty() {
                        authors.push(FinderExtAuthor {
                            username,
                            nickname,
                            head_url: opt_str(&cf, 3)?.filter(|s| !s.is_empty()),
                            signature: opt_str(&cf, 5)?.unwrap_or_default(),
                            followed: opt_u32(&cf, 6)?.unwrap_or(1) != 0,
                        });
                    }
                }
            }
            Ok(FinderExtReply {
                feeds: Vec::new(),
                authors,
                liked: None,
                followed: None,
                comment_id: None,
                has_more: opt_u32(&f, 4)?.unwrap_or(0) != 0,
                last_buffer_base64: opt_bytes(&f, 3)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b)),
            })
        }
        "liked_list" | "history" | "topic" => {
            let lb = last_buf.clone();
            let (cgi, path, req_build): (u16, &'static str, Vec<Vec<u8>>) = match input.op {
                "liked_list" => {
                    let mut v = vec![p::bytes(5, &cat1_finder_base_req()?)];
                    if let Some(ref b) = lb {
                        v.push(p::bytes(4, b));
                    }
                    (FINDER_LIKED_LIST_CGI, FINDER_LIKED_LIST_PATH, v)
                }
                "history" => {
                    let mut v = vec![p::uint(5, 0), p::bytes(4, &cat1_finder_base_req()?)];
                    if let Some(ref b) = lb {
                        v.push(p::bytes(3, b));
                    }
                    (FINDER_HISTORY_CGI, FINDER_HISTORY_PATH, v)
                }
                _ => {
                    ensure!(!topic.is_empty(), "missing_topic");
                    let mut v = vec![
                        p::bytes(2, &cat1_finder_base_req()?),
                        p::uint(4, 1),
                        p::bytes(5, topic.as_bytes()),
                    ];
                    if let Some(ref b) = lb {
                        v.push(p::bytes(3, b));
                    }
                    (FINDER_TOPIC_LIST_CGI, FINDER_TOPIC_LIST_PATH, v)
                }
            };
            let f = call_cat1_cgi(
                rpc,
                cgi,
                path,
                true,
                Some(1),
                move |_, _| Ok(req_build.clone()),
                before_submit,
            )
            .await?;
            let mut feeds = Vec::new();
            for ob in repeated_bytes(&f, 2) {
                if let Some(feed) = decode_finder_ext_object(ob) {
                    feeds.push(feed);
                }
            }
            Ok(FinderExtReply {
                feeds,
                authors: Vec::new(),
                liked: None,
                followed: None,
                comment_id: None,
                has_more: opt_u32(&f, 4)?.unwrap_or(0) != 0,
                last_buffer_base64: opt_bytes(&f, 3)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b)),
            })
        }
        _ => anyhow::bail!("unsupported_finder_ext_op"),
    }
}

// ============================================================================
// 2. TextStatus Social (状态点赞/谁赞了我/状态统计)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TextStatusLikedUser {
    pub nickname: String,
    pub head_img_url: Option<String>,
    pub hash_username: String,
    pub create_time: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TextStatusSocialReply {
    pub liked_count: u32,
    pub live_member_count: u32,
    pub referenced_count: u32,
    pub likeds: Vec<TextStatusLikedUser>,
    pub liked: Option<bool>,
}

pub async fn text_status_social_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    status_id: Option<&str>,
    topic_id: Option<&str>,
    username: Option<&str>,
    cancel: bool,
    before_submit: F,
) -> Result<TextStatusSocialReply> {
    let sid = status_id.unwrap_or("").trim().to_owned();
    let tid = topic_id.unwrap_or("").trim().to_owned();
    let uname = username.unwrap_or("").trim().to_owned();

    match op {
        "like" => {
            ensure!(!sid.is_empty(), "missing_status_id");
            let _ = call_cat1_cgi(
                rpc,
                TEXT_STATUS_LIKE_CGI,
                TEXT_STATUS_LIKE_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::bytes(3, sid.as_bytes()),
                        boolean(5, cancel),
                        p::uint(6, 1),
                    ];
                    if !tid.is_empty() {
                        out.push(p::bytes(2, tid.as_bytes()));
                    }
                    if !uname.is_empty() {
                        out.push(p::bytes(4, uname.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(TextStatusSocialReply {
                liked_count: 0,
                live_member_count: 0,
                referenced_count: 0,
                likeds: Vec::new(),
                liked: Some(!cancel),
            })
        }
        "likeds" => {
            let f = call_cat1_cgi(
                rpc,
                TEXT_STATUS_SELF_LIKEDS_CGI,
                TEXT_STATUS_SELF_LIKEDS_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = Vec::new();
                    if !sid.is_empty() {
                        out.push(p::bytes(2, sid.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut likeds = Vec::new();
            for lb in repeated_bytes(&f, 2) {
                if let Ok(lf) = p::decode(lb) {
                    likeds.push(TextStatusLikedUser {
                        nickname: opt_str(&lf, 1)?.unwrap_or_default(),
                        head_img_url: opt_str(&lf, 2)?.filter(|s| !s.is_empty()),
                        hash_username: opt_str(&lf, 3)?.unwrap_or_default(),
                        create_time: opt_u32(&lf, 5)?.unwrap_or(0),
                    });
                }
            }
            Ok(TextStatusSocialReply {
                liked_count: likeds.len() as u32,
                live_member_count: 0,
                referenced_count: 0,
                likeds,
                liked: None,
            })
        }
        _ => {
            let f = call_cat1_cgi(
                rpc,
                TEXT_STATUS_SELF_INFO_CGI,
                TEXT_STATUS_SELF_INFO_PATH,
                true,
                Some(1),
                |_, _| Ok(vec![]),
                before_submit,
            )
            .await?;
            Ok(TextStatusSocialReply {
                liked_count: opt_u32(&f, 2)?.unwrap_or(0),
                live_member_count: opt_u32(&f, 3)?.unwrap_or(0),
                referenced_count: opt_u32(&f, 4)?.unwrap_or(0),
                likeds: Vec::new(),
                liked: None,
            })
        }
    }
}

// ============================================================================
// 3. Emoji Store & Input Recommend (表情商店与联想)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EmojiStorePack {
    pub product_id: String,
    pub pack_name: String,
    pub pack_desc: String,
    pub icon_url: Option<String>,
    pub cover_url: Option<String>,
    pub price: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EmojiItemSummary {
    pub md5: String,
    pub url: Option<String>,
    pub thumb_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub encrypt_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aes_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extern_url: Option<String>,
    pub product_id: Option<String>,
    pub meaning: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EmojiStoreReply {
    pub packs: Vec<EmojiStorePack>,
    pub items: Vec<EmojiItemSummary>,
    pub detail_pack: Option<EmojiStorePack>,
    #[serde(default)]
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

fn decode_optional_cursor(cursor_base64: Option<&str>) -> Option<Vec<u8>> {
    cursor_base64
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| STANDARD.decode(s).ok())
        .filter(|b| !b.is_empty())
}

fn decode_emotion_list_reply(f: &[p::Field]) -> Result<EmojiStoreReply> {
    let ret = base_ret_at(f, 1).unwrap_or(0);
    let next_cursor_base64 = p::optional_data(f, 2)?
        .and_then(|b| p::decode(b).ok())
        .and_then(|bf| {
            p::optional_data(&bf, 2)
                .ok()
                .flatten()
                .filter(|b| !b.is_empty())
                .map(|b| STANDARD.encode(b))
        });
    let has_more = matches!(ret, 2 | 3) && next_cursor_base64.is_some();
    let mut packs = Vec::new();
    for pb in repeated_bytes(f, 4) {
        if let Ok(pf) = p::decode(pb) {
            let product_id = opt_str(&pf, 1)?.unwrap_or_default();
            let pack_name = opt_str(&pf, 3)?.unwrap_or_default();
            if !product_id.is_empty() && !pack_name.is_empty() {
                packs.push(EmojiStorePack {
                    product_id,
                    icon_url: opt_str(&pf, 2)?.filter(|s| !s.is_empty()),
                    pack_name,
                    pack_desc: opt_str(&pf, 4)?.unwrap_or_default(),
                    price: opt_str(&pf, 6)?.unwrap_or_default(),
                    cover_url: opt_str(&pf, 9)?.filter(|s| !s.is_empty()),
                });
            }
        }
    }
    Ok(EmojiStoreReply {
        packs,
        items: Vec::new(),
        detail_pack: None,
        has_more,
        next_cursor_base64,
        session_id: None,
    })
}

fn decode_emoji_info_fields(ef: &[p::Field], meaning_override: &str) -> Result<EmojiItemSummary> {
    let md5 = opt_str(ef, 1)?.unwrap_or_default();
    let url = opt_str(ef, 2)?.filter(|s| !s.is_empty());
    let thumb_url = opt_str(ef, 3)?.filter(|s| !s.is_empty());
    let encrypt_url = opt_str(ef, 5)?.filter(|s| !s.is_empty());
    let aes_key = opt_str(ef, 6)?.filter(|s| !s.is_empty());
    let product_id = opt_str(ef, 7)?.filter(|s| !s.is_empty());
    let extern_url = opt_str(ef, 8)?.filter(|s| !s.is_empty());
    let meaning = if meaning_override.is_empty() {
        opt_str(ef, 16)?.unwrap_or_default()
    } else {
        meaning_override.to_owned()
    };
    Ok(EmojiItemSummary {
        md5,
        url,
        thumb_url,
        encrypt_url,
        aes_key,
        extern_url,
        product_id,
        meaning,
    })
}

fn decode_recommend_panel_emoji_reply(f: &[p::Field]) -> Result<EmojiStoreReply> {
    let mut items = Vec::new();
    for rb in repeated_bytes(f, 2) {
        if let Ok(rf) = p::decode(rb) {
            let meaning = opt_str(&rf, 2)?.unwrap_or_default();
            if let Ok(Some(eb)) = p::optional_data(&rf, 1) {
                if let Ok(ef) = p::decode(eb) {
                    let item = decode_emoji_info_fields(&ef, &meaning)?;
                    if !item.md5.is_empty()
                        || item.url.is_some()
                        || item.thumb_url.is_some()
                        || item.encrypt_url.is_some()
                        || item.extern_url.is_some()
                    {
                        items.push(item);
                    }
                }
            }
        }
    }
    let session_id = opt_str(f, 3)?.filter(|s| !s.is_empty());
    let next_cursor_base64 = p::optional_data(f, 4)?
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    let has_more = next_cursor_base64.is_some() && !items.is_empty();
    Ok(EmojiStoreReply {
        packs: Vec::new(),
        items,
        detail_pack: None,
        has_more,
        next_cursor_base64,
        session_id,
    })
}

/// Build `RecommendPanelEmojiRequest` fields per WeChat 8.0.81 (NO `BaseRequest`):
/// 1=query, 2=chatId, 3=sessionId, 5=pageBuff, 6=scene, 9=source.
fn recommend_panel_emoji_fields(
    query: &str,
    chat_id: &str,
    session_id: &str,
    page_buff: Option<&[u8]>,
    scene: u32,
    source: u32,
) -> Vec<Vec<u8>> {
    let mut fields = vec![
        p::bytes(1, query.as_bytes()),
        p::bytes(2, chat_id.as_bytes()),
        p::bytes(3, session_id.as_bytes()),
    ];
    if let Some(buf) = page_buff.filter(|b| !b.is_empty()) {
        fields.push(p::bytes(5, buf));
    }
    fields.push(p::uint(6, u64::from(scene)));
    fields.push(p::uint(9, u64::from(source)));
    fields
}

/// Encode `RecommendPanelEmojiRequest` per WeChat 8.0.81 (NO `BaseRequest`):
/// 1=query, 2=chatId, 3=sessionId, 5=pageBuff, 6=scene, 9=source.
pub fn encode_recommend_panel_emoji_request(
    query: &str,
    chat_id: &str,
    session_id: &str,
    page_buff: Option<&[u8]>,
    scene: u32,
    source: u32,
) -> Result<Vec<u8>> {
    p::message(&recommend_panel_emoji_fields(
        query,
        chat_id,
        session_id,
        page_buff,
        scene,
        source,
    ))
}

fn json_str_at<'a>(map: &'a serde_json::Map<String, serde_json::Value>, keys: &[&str]) -> Option<String> {
    for &k in keys {
        if let Some(s) = map.get(k).and_then(|v| v.as_str()) {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

fn extract_websearch_emoji_items_from_value(
    val: &serde_json::Value,
    items: &mut Vec<EmojiItemSummary>,
    seen: &mut std::collections::HashSet<String>,
) {
    if items.len() >= 80 {
        return;
    }
    match val {
        serde_json::Value::String(s) => {
            let trimmed = s.trim();
            if (trimmed.starts_with('{') || trimmed.starts_with('[')) && trimmed.len() > 2 {
                if let Ok(nested) = serde_json::from_str::<serde_json::Value>(trimmed) {
                    extract_websearch_emoji_items_from_value(&nested, items, seen);
                }
            }
        }
        serde_json::Value::Array(arr) => {
            for elem in arr {
                extract_websearch_emoji_items_from_value(elem, items, seen);
            }
        }
        serde_json::Value::Object(map) => {
            let md5 = json_str_at(map, &["md5", "Md5", "emojiMd5", "emojiMD5", "externMd5", "hevcMd5", "hevc_md5"])
                .unwrap_or_default();
            let url = json_str_at(map, &["emojiUrl", "url"]);
            let thumb_url = json_str_at(map, &["thumbUrl", "thumb_url", "thumb"]);
            let encrypt_url = json_str_at(map, &["encryptUrl", "encrypt_url"]);
            let aes_key = json_str_at(map, &["aesKey", "aes_key"]);
            let extern_url = json_str_at(map, &["externUrl", "hevcUrl", "hevc_url"]);
            let product_id = json_str_at(map, &["productID", "productId", "pid"]);
            let meaning = json_str_at(map, &["meaning", "emojiDesc", "desc", "title"]).unwrap_or_default();

            let has_media = url.is_some()
                || thumb_url.is_some()
                || encrypt_url.is_some()
                || extern_url.is_some();
            if has_media {
                let dedup = if !md5.is_empty() {
                    md5.clone()
                } else {
                    url.clone()
                        .or_else(|| encrypt_url.clone())
                        .or_else(|| extern_url.clone())
                        .or_else(|| thumb_url.clone())
                        .unwrap_or_default()
                };
                if !dedup.is_empty() && seen.insert(dedup) {
                    items.push(EmojiItemSummary {
                        md5,
                        url,
                        thumb_url,
                        encrypt_url,
                        aes_key,
                        extern_url,
                        product_id,
                        meaning,
                    });
                }
            }

            for v in map.values() {
                extract_websearch_emoji_items_from_value(v, items, seen);
            }
        }
        _ => {}
    }
}

pub fn decode_websearch_emoticon_reply(raw: &[u8], session_id: Option<&str>) -> Result<EmojiStoreReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "websearch_emoji_response_too_large");
    let f = p::decode(raw)?;
    check_base_response_codes(&f, 1, &[0])?;
    let mut items = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for field in &f {
        if let p::Value::Bytes(b) = &field.value {
            if let Ok(text) = std::str::from_utf8(b) {
                let trimmed = text.trim();
                if trimmed.starts_with('{') || trimmed.starts_with('[') {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
                        extract_websearch_emoji_items_from_value(&val, &mut items, &mut seen);
                    }
                }
            }
        }
    }
    Ok(EmojiStoreReply {
        packs: Vec::new(),
        items,
        detail_pack: None,
        has_more: false,
        next_cursor_base64: None,
        session_id: session_id.map(str::to_owned),
    })
}

pub async fn emoji_store_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    query: Option<&str>,
    product_id: Option<&str>,
    req_type: u32,
    cursor_base64: Option<&str>,
    session_id: Option<&str>,
    before_submit: F,
) -> Result<EmojiStoreReply> {
    emoji_store_action_with_chat_guarded(
        rpc,
        op,
        query,
        product_id,
        None,
        req_type,
        cursor_base64,
        session_id,
        before_submit,
    )
    .await
}

pub async fn emoji_store_action_with_chat_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    query: Option<&str>,
    product_id: Option<&str>,
    chat_id: Option<&str>,
    req_type: u32,
    cursor_base64: Option<&str>,
    session_id: Option<&str>,
    before_submit: F,
) -> Result<EmojiStoreReply> {
    let q = query.unwrap_or("").trim().to_owned();
    let pid = product_id.unwrap_or("").trim().to_owned();
    let cid = chat_id.unwrap_or("").trim().to_owned();
    let cursor_bytes = decode_optional_cursor(cursor_base64);
    let sid_arg = session_id.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);

    match op {
        "recommend" => {
            ensure!(!q.is_empty(), "missing_query");
            let session = sid_arg.unwrap_or_else(|| {
                format!(
                    "{}",
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis())
                        .unwrap_or(1)
                )
            });

            let is_first_page = cursor_bytes.is_none();
            let scenes: &[u32] = if is_first_page { &[2, 4] } else { &[2] };
            let mut last_err: Option<anyhow::Error> = None;

            for &scene in scenes {
                let q_copy = q.clone();
                let cid_copy = cid.clone();
                let sess_copy = session.clone();
                let cur_copy = cursor_bytes.clone();
                match call_cat1_cgi_codes(
                    rpc,
                    RECOMMEND_PANEL_EMOJI_CGI,
                    RECOMMEND_PANEL_EMOJI_PATH,
                    false,
                    Some(1),
                    &[0, 2],
                    move |_, _| {
                        Ok(recommend_panel_emoji_fields(
                            &q_copy,
                            &cid_copy,
                            &sess_copy,
                            cur_copy.as_deref(),
                            scene,
                            1,
                        ))
                    },
                    &before_submit,
                )
                .await
                {
                    Ok(f) => {
                        if let Ok(mut reply) = decode_recommend_panel_emoji_reply(&f) {
                            if !reply.items.is_empty() {
                                if reply.session_id.is_none() {
                                    reply.session_id = Some(session);
                                }
                                return Ok(reply);
                            }
                        }
                    }
                    Err(e) => last_err = Some(e),
                }
            }

            // Fallback on first page: WeChat 8.0.81 WSEmoticonSearchCGI (CGI 719, businessType 256, scene 71)
            if is_first_page {
                let q_ws = q.clone();
                let sess_ws = session.clone();
                let sess_dec = session.clone();
                match call_cgi_ios_first(
                    rpc,
                    move |_, _| {
                        let body = crate::ecosystem_ext::encode_web_search_request_with_offset(
                            &q_ws,
                            256,
                            71,
                            0,
                            "",
                            &sess_ws,
                        )?;
                        Ok((
                            crate::ecosystem_ext::MM_WEB_SEARCH_CGI,
                            Cow::Borrowed(crate::ecosystem_ext::MM_WEB_SEARCH_PATH),
                            body,
                        ))
                    },
                    move |_, raw| decode_websearch_emoticon_reply(raw, Some(&sess_dec)),
                    &before_submit,
                )
                .await
                {
                    Ok(reply) if !reply.items.is_empty() => return Ok(reply),
                    Ok(empty_reply) => {
                        if last_err.is_none() {
                            return Ok(empty_reply);
                        }
                    }
                    Err(e) => {
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                    }
                }
            }

            match last_err {
                Some(e) => Err(e),
                None => Ok(EmojiStoreReply {
                    packs: Vec::new(),
                    items: Vec::new(),
                    detail_pack: None,
                    has_more: false,
                    next_cursor_base64: None,
                    session_id: Some(session),
                }),
            }
        }
        "detail" => {
            ensure!(!pid.is_empty(), "missing_product_id");
            let f = call_cat1_cgi_codes(
                rpc,
                GET_EMOTION_DETAIL_CGI,
                GET_EMOTION_DETAIL_PATH,
                true,
                Some(1),
                &[0, 2],
                move |_, _| Ok(vec![p::bytes(2, pid.as_bytes()), p::uint(3, 3), p::int32(4, -1)]),
                before_submit,
            )
            .await?;
            let detail_pack = p::optional_data(&f, 2)?
                .and_then(|b| p::decode(b).ok())
                .map(|df| EmojiStorePack {
                    product_id: opt_str(&df, 1).ok().flatten().unwrap_or_default(),
                    icon_url: opt_str(&df, 2).ok().flatten().filter(|s| !s.is_empty()),
                    pack_name: opt_str(&df, 3).ok().flatten().unwrap_or_default(),
                    pack_desc: opt_str(&df, 4).ok().flatten().unwrap_or_default(),
                    price: opt_str(&df, 6).ok().flatten().unwrap_or_default(),
                    cover_url: opt_str(&df, 11).ok().flatten().filter(|s| !s.is_empty()),
                });
            let mut items = Vec::new();
            for eb in repeated_bytes(&f, 3) {
                if let Ok(ef) = p::decode(eb) {
                    items.push(decode_emoji_info_fields(&ef, "")?);
                }
            }
            Ok(EmojiStoreReply {
                packs: Vec::new(),
                items,
                detail_pack,
                has_more: false,
                next_cursor_base64: None,
                session_id: None,
            })
        }
        _ => {
            let rtype = if req_type == 0 { 5 } else { req_type };
            let f = call_cat1_cgi_codes(
                rpc,
                GET_EMOTION_LIST_CGI,
                GET_EMOTION_LIST_PATH,
                true,
                Some(1),
                &[0, 2, 3],
                move |_, _| {
                    let req_buf = match cursor_bytes.as_deref() {
                        Some(buf) if !buf.is_empty() => p::buffer(buf),
                        _ => p::buffer(&[]),
                    };
                    Ok(vec![p::bytes(2, &req_buf), p::uint(3, u64::from(rtype)), p::uint(4, 5)])
                },
                before_submit,
            )
            .await?;
            decode_emotion_list_reply(&f)
        }
    }
}

// ============================================================================
// 4. Ting Advanced (自建歌单/歌曲评论/星标)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingCommentEntry {
    pub comment_id: String,
    pub nickname: String,
    pub head_img: Option<String>,
    pub content: String,
    pub like_num: u32,
    pub create_time: u32,
    #[serde(default)]
    pub is_liked: bool,
    #[serde(default)]
    pub is_mine: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingAdvancedReply {
    pub category_id: Option<String>,
    pub starred: Option<bool>,
    pub comments: Vec<TingCommentEntry>,
    pub comment_num: u32,
}

pub async fn ting_advanced_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    listen_id: Option<&str>,
    category_id: Option<&str>,
    name: Option<&str>,
    content: Option<&str>,
    cancel: bool,
    before_submit: F,
) -> Result<TingAdvancedReply> {
    ting_advanced_action_ext_guarded(
        rpc,
        op,
        listen_id,
        category_id,
        name,
        content,
        None,
        None,
        cancel,
        before_submit,
    )
    .await
}

pub async fn ting_advanced_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    listen_id: Option<&str>,
    category_id: Option<&str>,
    name: Option<&str>,
    content: Option<&str>,
    comment_id: Option<&str>,
    reply_to: Option<&str>,
    cancel: bool,
    before_submit: F,
) -> Result<TingAdvancedReply> {
    let lid = listen_id.unwrap_or("").trim().to_owned();
    let cid = category_id.unwrap_or("").trim().to_owned();
    let album_name = name.unwrap_or("").trim().to_owned();
    let text = content.unwrap_or("").trim().to_owned();
    let cmt_id = comment_id.unwrap_or("").trim().to_owned();
    let reply_nick = reply_to.unwrap_or("").trim().to_owned();

    match op {
        "create_album" => {
            ensure!(!album_name.is_empty(), "missing_album_name");
            let f = call_cat1_cgi(
                rpc,
                TING_CREATE_ALBUM_CGI,
                TING_CREATE_ALBUM_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, album_name.as_bytes()),
                        p::uint(3, 1),
                        boolean(7, true),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: opt_str(&f, 2)?.filter(|s| !s.is_empty()),
                starred: None,
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        "update_album" => {
            ensure!(!cid.is_empty() && !lid.is_empty(), "missing_album_or_listen_id");
            let op_type = if cancel { 2u64 } else { 1u64 };
            let _ = call_cat1_cgi(
                rpc,
                TING_UPDATE_ALBUM_CGI,
                TING_UPDATE_ALBUM_PATH,
                true,
                Some(1),
                move |_, _| {
                    let task = p::message(&[
                        p::bytes(1, cid.as_bytes()),
                        p::bytes(2, lid.as_bytes()),
                        p::uint(3, op_type),
                    ])?;
                    Ok(vec![p::bytes(2, &task)])
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: Some(category_id.unwrap_or("").trim().to_owned()),
                starred: None,
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        "comment_post" | "comment_reply" => {
            ensure!(!lid.is_empty() && !text.is_empty(), "missing_comment_params");
            let formatted = if op == "comment_reply" && !reply_nick.is_empty() {
                format!("回复 @{reply_nick}：{text}")
            } else {
                text.clone()
            };
            let target_cmt = cmt_id.clone();
            let _ = call_cat1_cgi(
                rpc,
                TING_COMMENT_POST_CGI,
                TING_COMMENT_POST_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut fields = vec![
                        p::bytes(2, lid.as_bytes()),
                        p::uint(3, 1),
                        p::bytes(4, formatted.as_bytes()),
                    ];
                    if !target_cmt.is_empty() {
                        fields.push(p::bytes(6, target_cmt.as_bytes()));
                    }
                    Ok(fields)
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: None,
                starred: None,
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        "comment_like" => {
            ensure!(!lid.is_empty() && !cmt_id.is_empty(), "missing_comment_params");
            let lid_req = lid.clone();
            let cid_req = cmt_id.clone();
            let _ = call_cat1_cgi(
                rpc,
                7310,
                "/cgi-bin/mmlistenappsvr/like",
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, lid_req.as_bytes()),
                        boolean(3, cancel),
                        p::bytes(4, cid_req.as_bytes()),
                        p::uint(6, 3),
                        p::uint(11, 1),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: None,
                starred: None,
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        "comment_delete" => {
            ensure!(!lid.is_empty() && !cmt_id.is_empty(), "missing_comment_params");
            let lid_req = lid.clone();
            let cid_req = cmt_id.clone();
            let _ = call_cat1_cgi(
                rpc,
                TING_COMMENT_POST_CGI,
                TING_COMMENT_POST_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, lid_req.as_bytes()),
                        p::uint(3, 2),
                        p::bytes(6, cid_req.as_bytes()),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: None,
                starred: None,
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        "comment_list" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let f = call_cat1_cgi(
                rpc,
                TING_COMMENT_INFO_CGI,
                TING_COMMENT_INFO_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, lid.as_bytes()), p::uint(4, 1)]),
                before_submit,
            )
            .await?;
            let mut comments = Vec::new();
            let mut comment_num = 0;
            for rb in repeated_bytes(&f, 2) {
                if let Ok(rf) = p::decode(rb) {
                    comment_num = opt_u32(&rf, 7)?.unwrap_or(comment_num);
                    for cb in repeated_bytes(&rf, 11) {
                        if let Ok(cf) = p::decode(cb) {
                            let (nick, head, c_user) = p::optional_data(&cf, 2)?
                                .and_then(|ub| p::decode(ub).ok())
                                .map(|uf| {
                                    (
                                        opt_str(&uf, 3).ok().flatten().unwrap_or_default(),
                                        opt_str(&uf, 4).ok().flatten().filter(|s| !s.is_empty()),
                                        opt_str(&uf, 2).ok().flatten().unwrap_or_default(),
                                    )
                                })
                                .unwrap_or_default();
                            let raw_content = opt_str(&cf, 7)?.unwrap_or_default();
                            let is_liked = opt_u32(&cf, 3)?.unwrap_or(0) != 0;
                            let reply_to = raw_content.strip_prefix("回复 @").and_then(|rest| {
                                rest.split_once('：').or_else(|| rest.split_once(':')).map(|(n, _)| n.trim().to_owned())
                            });
                            comments.push(TingCommentEntry {
                                comment_id: opt_str(&cf, 1)?.unwrap_or_default(),
                                nickname: if nick.is_empty() { "听友".into() } else { nick },
                                head_img: head,
                                content: raw_content,
                                like_num: opt_u32(&cf, 5)?.unwrap_or(0),
                                create_time: opt_u32(&cf, 10)?.unwrap_or(0),
                                is_liked,
                                is_mine: false,
                                reply_to,
                                username: (!c_user.is_empty()).then_some(c_user),
                            });
                        }
                    }
                }
            }
            Ok(TingAdvancedReply {
                category_id: None,
                starred: None,
                comments,
                comment_num,
            })
        }
        "star" => {
            ensure!(!lid.is_empty() || !cid.is_empty(), "missing_star_target");
            let _ = call_cat1_cgi(
                rpc,
                TING_STAR_CGI,
                TING_STAR_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![boolean(3, cancel)];
                    if !lid.is_empty() {
                        out.push(p::bytes(2, lid.as_bytes()));
                    }
                    if !cid.is_empty() {
                        out.push(p::bytes(4, cid.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(TingAdvancedReply {
                category_id: None,
                starred: Some(!cancel),
                comments: Vec::new(),
                comment_num: 0,
            })
        }
        _ => anyhow::bail!("unsupported_ting_advanced_op"),
    }
}

// ============================================================================
// 5. RingBack (微信来电铃声)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RingBackItem {
    pub ring_id: String,
    pub ring_type: u32,
    pub title: String,
    pub author: String,
    pub cover_url: Option<String>,
    pub audio_url: Option<String>,
    pub duration_ms: u32,
    pub setting_count: u32,
    pub friend_username: Option<String>,
    #[serde(default)]
    pub finder_nonce_id: Option<String>,
    #[serde(default)]
    pub start_ts: u32,
    #[serde(default)]
    pub end_ts: u32,
    #[serde(default)]
    pub update_time: u32,
    #[serde(default)]
    pub seq: u64,
    #[serde(default)]
    pub is_invalid: bool,
    #[serde(default)]
    pub finder_username: Option<String>,
    #[serde(default)]
    pub is_exclusive: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RingBackReply {
    pub items: Vec<RingBackItem>,
    pub set_ok: Option<bool>,
    #[serde(default)]
    pub has_more: bool,
    #[serde(default)]
    pub next_offset: u32,
    #[serde(default)]
    pub next_seq: u64,
    #[serde(default)]
    pub decode_key: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct RingBackActionInput<'a> {
    pub op: &'a str,
    pub query: Option<&'a str>,
    pub ring_id: Option<&'a str>,
    pub ring_type: u32,
    pub finder_nonce_id: Option<&'a str>,
    pub username: Option<&'a str>,
    pub start_ts: u32,
    pub end_ts: u32,
    pub offset: u32,
    pub cli_min_seq: u64,
    pub is_sender: bool,
}

fn decode_ringback_detail(bytes: &[u8], friend_username: Option<String>) -> Option<RingBackItem> {
    let df = p::decode(bytes).ok()?;
    let rtype = opt_u32(&df, 1).ok().flatten().unwrap_or(1);
    let is_invalid = opt_u32(&df, 5).ok().flatten().unwrap_or(0) != 0;
    if let Ok(Some(mb)) = p::optional_data(&df, 2) {
        if let Ok(mf) = p::decode(mb) {
            let sid = p::optional_data(&mf, 1)
                .ok()
                .flatten()
                .and_then(|rb| p::decode(rb).ok())
                .and_then(|rf| {
                    opt_u32(&rf, 1)
                        .ok()
                        .flatten()
                        .map(|v| v.to_string())
                        .or_else(|| opt_str(&rf, 1).ok().flatten())
                })
                .unwrap_or_default();
            let title = opt_str(&mf, 2).ok().flatten().unwrap_or_default();
            let singers: Vec<String> = repeated_bytes(&mf, 3)
                .into_iter()
                .filter_map(|b| std::str::from_utf8(b).ok())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect();
            let author = singers.join(" / ");
            let raw_duration = opt_u64(&mf, 6).ok().flatten().unwrap_or(0);
            let duration_ms = if raw_duration > 0 && raw_duration < 1000 {
                (raw_duration * 1000) as u32
            } else {
                raw_duration.min(u64::from(u32::MAX)) as u32
            };
                if !title.is_empty() || !sid.is_empty() {
                    let is_exclusive = friend_username.is_some();
                    return Some(RingBackItem {
                        ring_id: if sid.is_empty() { title.clone() } else { sid },
                        ring_type: if rtype == 0 { 1 } else { rtype },
                        title,
                        author,
                        cover_url: opt_str(&mf, 4).ok().flatten().filter(|s| !s.is_empty()),
                        audio_url: opt_str(&mf, 5).ok().flatten().filter(|s| !s.is_empty()),
                        duration_ms,
                        setting_count: opt_u64(&mf, 9).ok().flatten().unwrap_or(0).min(u64::from(u32::MAX)) as u32,
                        friend_username,
                        finder_nonce_id: None,
                        start_ts: 0,
                        end_ts: 0,
                        update_time: 0,
                        seq: 0,
                        is_invalid,
                        finder_username: None,
                        is_exclusive,
                    });
                }
        }
    }
    if let Ok(Some(fb)) = p::optional_data(&df, 3) {
        if let Ok(ff) = p::decode(fb) {
            let ring_inner = p::optional_data(&ff, 1)
                .ok()
                .flatten()
                .and_then(|rb| p::decode(rb).ok());
            let fid = ring_inner
                .as_ref()
                .and_then(|rf| opt_u64(rf, 1).ok().flatten())
                .map(|v| v.to_string())
                .unwrap_or_default();
            let nonce_id = ring_inner
                .as_ref()
                .and_then(|rf| opt_str(rf, 2).ok().flatten())
                .filter(|s| !s.is_empty());
            let new_bgm = p::optional_data(&ff, 17)
                .ok()
                .flatten()
                .and_then(|b| p::decode(b).ok());
            let bgm_song = new_bgm
                .as_ref()
                .and_then(|nf| opt_str(nf, 1).ok().flatten())
                .filter(|s| !s.is_empty());
            let bgm_singer = new_bgm
                .as_ref()
                .and_then(|nf| opt_str(nf, 2).ok().flatten())
                .filter(|s| !s.is_empty());
            let title = opt_str(&ff, 14)
                .ok()
                .flatten()
                .filter(|s| !s.is_empty())
                .or(bgm_song)
                .or_else(|| opt_str(&ff, 5).ok().flatten().filter(|s| !s.is_empty()))
                .unwrap_or_else(|| "视频号铃声".into());
            let author = opt_str(&ff, 4)
                .ok()
                .flatten()
                .filter(|s| !s.is_empty())
                .or(bgm_singer)
                .unwrap_or_default();
            let is_exclusive = friend_username.is_some();
            return Some(RingBackItem {
                ring_id: fid,
                ring_type: 2,
                title,
                author,
                cover_url: opt_str(&ff, 3).ok().flatten().filter(|s| !s.is_empty()),
                audio_url: None,
                duration_ms: 0,
                setting_count: opt_u64(&ff, 9).ok().flatten().unwrap_or(0).min(u64::from(u32::MAX)) as u32,
                friend_username,
                finder_nonce_id: nonce_id,
                start_ts: 0,
                end_ts: 0,
                update_time: 0,
                seq: 0,
                is_invalid,
                finder_username: opt_str(&ff, 8).ok().flatten().filter(|s| !s.is_empty()),
                is_exclusive,
            });
        }
    }
    None
}

fn encode_music_or_finder_parts(
    ring_type: u32,
    ring_id: &str,
    finder_nonce_id: Option<&str>,
) -> Result<(u32, Vec<u8>)> {
    let rtype = if ring_type == 2 { 2 } else { 1 };
    let inner = if rtype == 2 {
        let oid = ring_id.trim().parse::<u64>().unwrap_or(0);
        let mut fields = vec![p::uint(1, oid)];
        if let Some(nonce) = finder_nonce_id.map(str::trim).filter(|s| !s.is_empty()) {
            fields.push(p::bytes(2, nonce.as_bytes()));
        }
        p::message(&fields)?
    } else {
        let sid = ring_id.trim().parse::<u32>().unwrap_or(0);
        p::message(&[p::uint(1, u64::from(sid))])?
    };
    Ok((rtype, inner))
}

fn encode_ringback_pb(
    ring_type: u32,
    ring_id: &str,
    finder_nonce_id: Option<&str>,
    start_ts: u32,
    end_ts: u32,
) -> Result<Vec<u8>> {
    let (rtype, inner) = encode_music_or_finder_parts(ring_type, ring_id, finder_nonce_id)?;
    let mut fields = vec![p::uint(1, u64::from(rtype))];
    if start_ts > 0 {
        fields.push(p::uint(2, u64::from(start_ts)));
    }
    if end_ts > 0 {
        fields.push(p::uint(3, u64::from(end_ts)));
    }
    if rtype == 2 {
        fields.push(p::bytes(5, &inner));
    } else {
        fields.push(p::bytes(4, &inner));
    }
    p::message(&fields)
}

fn encode_simple_ringback_pb(
    ring_type: u32,
    ring_id: &str,
    finder_nonce_id: Option<&str>,
) -> Result<Vec<u8>> {
    let (rtype, inner) = encode_music_or_finder_parts(ring_type, ring_id, finder_nonce_id)?;
    if rtype == 2 {
        p::message(&[p::uint(1, 2), p::bytes(3, &inner)])
    } else {
        p::message(&[p::uint(1, 1), p::bytes(2, &inner)])
    }
}

fn decode_recommend_ringback_resp(f: &[p::Field], req_offset: u32) -> RingBackReply {
    let has_more = opt_u32(f, 2).ok().flatten().unwrap_or(0) != 0;
    let mut max_offset = req_offset;
    let mut items = Vec::new();
    for ib in repeated_bytes(f, 3) {
        if let Ok(inf) = p::decode(ib) {
            if let Some(item_off) = opt_u32(&inf, 1).ok().flatten() {
                max_offset = max_offset.max(item_off);
            }
            if let Ok(Some(db)) = p::optional_data(&inf, 2) {
                if let Some(it) = decode_ringback_detail(db, None) {
                    items.push(it);
                    continue;
                }
            }
            if let Ok(Some(db)) = p::optional_data(&inf, 1) {
                if let Some(it) = decode_ringback_detail(db, None) {
                    items.push(it);
                    continue;
                }
            }
        }
        if let Some(it) = decode_ringback_detail(ib, None) {
            items.push(it);
        }
    }
    let next_offset = if max_offset > req_offset {
        max_offset
    } else {
        req_offset.saturating_add(items.len() as u32)
    };
    RingBackReply {
        items,
        set_ok: None,
        has_more,
        next_offset,
        next_seq: 0,
        decode_key: None,
    }
}

fn decode_search_ringback_resp(f: &[p::Field], req_offset: u32) -> RingBackReply {
    let has_more = opt_u32(f, 2).ok().flatten().unwrap_or(0) != 0;
    let mut max_offset = req_offset;
    let mut items = Vec::new();
    for ib in repeated_bytes(f, 3) {
        if let Ok(sf) = p::decode(ib) {
            if let Some(item_off) = opt_u32(&sf, 2).ok().flatten() {
                max_offset = max_offset.max(item_off);
            }
            if let Ok(Some(db)) = p::optional_data(&sf, 1) {
                if let Some(it) = decode_ringback_detail(db, None) {
                    items.push(it);
                }
            }
        }
    }
    let next_offset = if max_offset > req_offset {
        max_offset
    } else {
        req_offset.saturating_add(items.len() as u32)
    };
    RingBackReply {
        items,
        set_ok: None,
        has_more,
        next_offset,
        next_seq: 0,
        decode_key: None,
    }
}

fn decode_all_friend_ringback_resp(f: &[p::Field]) -> Result<RingBackReply> {
    let has_more = opt_u32(f, 2).ok().flatten().unwrap_or(0) != 0;
    let mut next_seq = 0u64;
    let mut items = Vec::new();
    for ib in repeated_bytes(f, 3) {
        if let Ok(inf) = p::decode(ib) {
            let friend = opt_str(&inf, 1)?.filter(|s| !s.is_empty());
            let seq = opt_u64(&inf, 4).ok().flatten().unwrap_or(0);
            if seq > 0 && (next_seq == 0 || seq < next_seq) {
                next_seq = seq;
            }
            let (start_ts, end_ts) = p::optional_data(&inf, 2)
                .ok()
                .flatten()
                .and_then(|rb| p::decode(rb).ok())
                .map(|rf| (opt_u32(&rf, 2).ok().flatten().unwrap_or(0), opt_u32(&rf, 3).ok().flatten().unwrap_or(0)))
                .unwrap_or((0, 0));
            if let Some(mut it) = p::optional_data(&inf, 3)
                .ok()
                .flatten()
                .and_then(|db| decode_ringback_detail(db, friend.clone()))
                .or_else(|| {
                    p::optional_data(&inf, 2)
                        .ok()
                        .flatten()
                        .and_then(|db| decode_ringback_detail(db, friend.clone()))
                })
            {
                it.start_ts = start_ts;
                it.end_ts = end_ts;
                it.seq = seq;
                it.is_exclusive = true;
                items.push(it);
            }
        }
    }
    Ok(RingBackReply {
        items,
        set_ok: None,
        has_more,
        next_offset: 0,
        next_seq,
        decode_key: None,
    })
}

fn decode_history_ringback_resp(f: &[p::Field]) -> RingBackReply {
    let has_more = opt_u32(f, 2).ok().flatten().unwrap_or(0) != 0;
    let mut next_seq = 0u64;
    let mut items = Vec::new();
    for ib in repeated_bytes(f, 3) {
        if let Ok(inf) = p::decode(ib) {
            let update_time = opt_u32(&inf, 2).ok().flatten().unwrap_or(0);
            let seq = opt_u64(&inf, 3).ok().flatten().unwrap_or(0);
            if seq > 0 && (next_seq == 0 || seq < next_seq) {
                next_seq = seq;
            }
            if let Some(mut it) = p::optional_data(&inf, 1)
                .ok()
                .flatten()
                .and_then(|db| decode_ringback_detail(db, None))
                .or_else(|| {
                    p::optional_data(&inf, 2)
                        .ok()
                        .flatten()
                        .and_then(|db| decode_ringback_detail(db, None))
                })
            {
                it.update_time = update_time;
                it.seq = seq;
                items.push(it);
            }
        }
    }
    RingBackReply {
        items,
        set_ok: None,
        has_more,
        next_offset: 0,
        next_seq,
        decode_key: None,
    }
}

fn decode_friend_ringback_entry(
    info_bytes: &[u8],
    friend_username: Option<String>,
    is_exclusive: bool,
) -> Option<RingBackItem> {
    let inf = p::decode(info_bytes).ok()?;
    let (start_ts, end_ts) = p::optional_data(&inf, 1)
        .ok()
        .flatten()
        .and_then(|rb| p::decode(rb).ok())
        .map(|rf| {
            (
                opt_u32(&rf, 2).ok().flatten().unwrap_or(0),
                opt_u32(&rf, 3).ok().flatten().unwrap_or(0),
            )
        })
        .unwrap_or((0, 0));
    let mut item = p::optional_data(&inf, 2)
        .ok()
        .flatten()
        .and_then(|db| decode_ringback_detail(db, friend_username))?;
    if item.is_invalid {
        return None;
    }
    item.start_ts = start_ts;
    item.end_ts = end_ts;
    item.is_exclusive = is_exclusive;
    Some(item)
}

fn decode_friend_ringback_resp(f: &[p::Field], peer_username: &str) -> RingBackReply {
    let mut items = Vec::new();
    if let Ok(Some(fb)) = p::optional_data(f, 2) {
        if let Some(it) = decode_friend_ringback_entry(fb, Some(peer_username.to_owned()), true) {
            items.push(it);
        }
    }
    if let Ok(Some(gb)) = p::optional_data(f, 3) {
        if let Some(it) = decode_friend_ringback_entry(gb, None, false) {
            items.push(it);
        }
    }
    RingBackReply {
        items,
        set_ok: None,
        has_more: false,
        next_offset: 0,
        next_seq: 0,
        decode_key: None,
    }
}

pub async fn ringback_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    input: RingBackActionInput<'_>,
    before_submit: F,
) -> Result<RingBackReply> {
    let q = input.query.unwrap_or("").trim().to_owned();
    let rid = input.ring_id.unwrap_or("").trim().to_owned();
    let nonce = input.finder_nonce_id.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
    let uname = input.username.unwrap_or("").trim().to_owned();
    let offset = input.offset;
    let cli_min_seq = input.cli_min_seq;
    let start_ts = input.start_ts;
    let end_ts = input.end_ts;
    let rtype = input.ring_type;

    match input.op {
        "search" => {
            ensure!(!q.is_empty(), "missing_query");
            let req_id = wechat_protocol::wire::unix_time().unwrap_or(1) as u64;
            let f = call_cat1_cgi(
                rpc,
                SEARCH_RINGBACK_CGI,
                SEARCH_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, q.as_bytes()),
                        p::uint(3, u64::from(offset)),
                        p::bytes(4, b"ringback-search"),
                        p::uint(5, req_id),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(decode_search_ringback_resp(&f, offset))
        }
        "my" => {
            let f = call_cat1_cgi(
                rpc,
                GET_MY_RINGBACK_CGI,
                GET_MY_RINGBACK_PATH,
                true,
                Some(1),
                |_, _| Ok(vec![]),
                before_submit,
            )
            .await?;
            let mut items = Vec::new();
            if let Ok(Some(eb)) = p::optional_data(&f, 2) {
                if let Ok(ef) = p::decode(eb) {
                    let s_ts = opt_u32(&ef, 2).ok().flatten().unwrap_or(0);
                    let e_ts = opt_u32(&ef, 3).ok().flatten().unwrap_or(0);
                    if let Ok(Some(db)) = p::optional_data(&ef, 1) {
                        if let Some(mut it) = decode_ringback_detail(db, None) {
                            it.start_ts = s_ts;
                            it.end_ts = e_ts;
                            items.push(it);
                        }
                    }
                }
            }
            Ok(RingBackReply {
                items,
                set_ok: None,
                has_more: false,
                next_offset: 0,
                next_seq: 0,
                decode_key: None,
            })
        }
        "friends" => {
            let f = call_cat1_cgi(
                rpc,
                GET_ALL_FRIEND_RINGBACK_CGI,
                GET_ALL_FRIEND_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, cli_min_seq)]),
                before_submit,
            )
            .await?;
            decode_all_friend_ringback_resp(&f)
        }
        "friend" | "get_friend" => {
            ensure!(!uname.is_empty(), "missing_username");
            let uname_req = uname.clone();
            let is_sender_val: u64 = if input.is_sender { 1 } else { 0 };
            let f = call_cat1_cgi(
                rpc,
                GET_FRIEND_RINGBACK_CGI,
                GET_FRIEND_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, uname_req.as_bytes()), p::uint(3, is_sender_val)]),
                before_submit,
            )
            .await?;
            Ok(decode_friend_ringback_resp(&f, &uname))
        }
        "history" => {
            let f = call_cat1_cgi(
                rpc,
                GET_HISTORY_RINGBACK_CGI,
                GET_HISTORY_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, cli_min_seq)]),
                before_submit,
            )
            .await?;
            Ok(decode_history_ringback_resp(&f))
        }
        "set" | "reset" | "unset" | "delete_friend" => {
            let is_reset = input.op != "set";
            if !is_reset {
                ensure!(!rid.is_empty(), "missing_ring_id");
            }
            let scope_type = if uname.is_empty() { 1u64 } else { 3u64 };
            let op_type = if is_reset { 2u64 } else { 1u64 };
            let _ = call_cat1_cgi(
                rpc,
                SET_RINGBACK_CGI,
                SET_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| {
                    let rb_inner = encode_ringback_pb(
                        rtype,
                        &rid,
                        nonce.as_deref(),
                        start_ts,
                        end_ts,
                    )?;
                    let mut out = vec![
                        p::uint(2, scope_type),
                        p::bytes(3, &rb_inner),
                        p::uint(5, op_type),
                    ];
                    if !uname.is_empty() {
                        out.push(p::bytes(4, uname.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(RingBackReply {
                items: Vec::new(),
                set_ok: Some(true),
                has_more: false,
                next_offset: 0,
                next_seq: 0,
                decode_key: None,
            })
        }
        "delete_history" => {
            ensure!(!rid.is_empty(), "missing_ring_id");
            let _ = call_cat1_cgi(
                rpc,
                DELETE_HISTORY_RINGBACK_CGI,
                DELETE_HISTORY_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| {
                    let simple = encode_simple_ringback_pb(rtype, &rid, nonce.as_deref())?;
                    let info = p::message(&[p::bytes(1, &simple)])?;
                    Ok(vec![p::bytes(2, &info)])
                },
                before_submit,
            )
            .await?;
            Ok(RingBackReply {
                items: Vec::new(),
                set_ok: Some(true),
                has_more: false,
                next_offset: 0,
                next_seq: 0,
                decode_key: None,
            })
        }
        "clear_history" => {
            let _ = call_cat1_cgi(
                rpc,
                CLEAR_ALL_HISTORY_RINGBACK_CGI,
                CLEAR_ALL_HISTORY_RINGBACK_PATH,
                true,
                Some(1),
                |_, _| Ok(vec![]),
                before_submit,
            )
            .await?;
            Ok(RingBackReply {
                items: Vec::new(),
                set_ok: Some(true),
                has_more: false,
                next_offset: 0,
                next_seq: 0,
                decode_key: None,
            })
        }
        "resolve_finder" => {
            let oid: u64 = rid.parse().unwrap_or(0);
            ensure!(oid != 0, "missing_object_id");
            let nonce_s = nonce.unwrap_or_default();
            let f = call_cat1_cgi(
                rpc,
                crate::ecosystem_ext::FINDER_COMMENTS_CGI,
                crate::ecosystem_ext::FINDER_COMMENTS_PATH,
                true,
                Some(1),
                move |_, _| {
                    let fbase = crate::ecosystem_ext::encode_finder_base_req(0)?;
                    let mut fields = vec![
                        p::uint(2, oid),
                        p::uint(4, 1), // needObject = 1
                        p::uint(9, 146),
                        p::bytes(13, &fbase),
                    ];
                    if !uname.is_empty() {
                        fields.push(p::bytes(7, uname.as_bytes()));
                    }
                    if !nonce_s.is_empty() {
                        fields.push(p::bytes(12, nonce_s.as_bytes()));
                    }
                    Ok(fields)
                },
                before_submit,
            )
            .await?;
            let feed = p::optional_data(&f, 3)?
                .and_then(crate::ecosystem_ext::decode_finder_object)
                .ok_or_else(|| anyhow::anyhow!("missing_finder_object"))?;
            let decode_key = feed.decode_key.clone();
            let item = RingBackItem {
                ring_id: feed.object_id.clone(),
                ring_type: 2,
                title: if feed.description.is_empty() { "视频号铃声".into() } else { feed.description.clone() },
                author: feed.nickname.clone(),
                cover_url: feed.cover_url.clone(),
                audio_url: feed.media_url.clone(),
                duration_ms: feed.duration_secs.saturating_mul(1000),
                setting_count: 0,
                friend_username: None,
                finder_nonce_id: if feed.nonce_id.is_empty() { None } else { Some(feed.nonce_id.clone()) },
                start_ts: 0,
                end_ts: 0,
                update_time: 0,
                seq: 0,
                is_invalid: false,
                finder_username: Some(feed.username.clone()).filter(|s| !s.is_empty()),
                is_exclusive: false,
            };
            Ok(RingBackReply {
                items: vec![item],
                set_ok: None,
                has_more: false,
                next_offset: 0,
                next_seq: 0,
                decode_key,
            })
        }
        _ => {
            let pull_type = if offset == 0 { 0u64 } else { 1u64 };
            let f = call_cat1_cgi(
                rpc,
                GET_RECOMMEND_RINGBACK_CGI,
                GET_RECOMMEND_RINGBACK_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::uint(2, u64::from(offset)),
                        p::bytes(3, b"ringback-rec"),
                        p::uint(4, pull_type),
                        p::uint(5, 1),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(decode_recommend_ringback_resp(&f, offset))
        }
    }
}

// ============================================================================
// 6. ChatRoom Extra (群详情/待办/特别关注/撤销二维码/仅管理员改群名/入群审批)
// ============================================================================

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ChatRoomExtraReply {
    pub announcement: Option<String>,
    pub announcement_editor: Option<String>,
    pub announcement_publish_time: u32,
    pub chatroom_status: u32,
    pub ok: bool,
    #[serde(default)]
    pub only_admin_topic: bool,
    #[serde(default)]
    pub require_verify: bool,
    #[serde(default)]
    pub room_tools: Vec<String>,
    #[serde(default)]
    pub top_msg_count: u32,
}

pub async fn chatroom_extra_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    room: &str,
    title: Option<&str>,
    todo_id: Option<&str>,
    usernames: &[String],
    ticket: Option<&str>,
    qrcode: Option<&str>,
    enabled: bool,
    before_submit: F,
) -> Result<ChatRoomExtraReply> {
    let room_s = room.trim().to_owned();
    ensure!(room_s.ends_with("@chatroom"), "invalid_chatroom");
    let t = title.unwrap_or("").trim().to_owned();
    let tid = todo_id.unwrap_or("").trim().to_owned();
    let tkt = ticket.unwrap_or("").trim().to_owned();
    let qr = qrcode.unwrap_or("").trim().to_owned();
    let users = usernames.to_vec();

    match op {
        "detail" => {
            let room_for_detail = room_s.clone();
            let f = call_cat1_cgi(
                rpc,
                GET_CHATROOM_DETAIL_CGI,
                GET_CHATROOM_DETAIL_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, room_for_detail.as_bytes())]),
                &before_submit,
            )
            .await?;
            let mut chatroom_status = opt_u32(&f, 6)?.unwrap_or(0);
            let mut room_tools = Vec::new();
            if let Ok(Some(rt_bytes)) = p::optional_data(&f, 8) {
                if let Ok(rtf) = p::decode(rt_bytes) {
                    for app_b in repeated_bytes(&rtf, 2) {
                        if let Ok(af) = p::decode(app_b) {
                            let uname = opt_str(&af, 1)?.unwrap_or_default();
                            let path = opt_str(&af, 2)?.unwrap_or_default();
                            if !uname.is_empty() {
                                if path.is_empty() {
                                    room_tools.push(uname);
                                } else {
                                    room_tools.push(format!("{uname}:{path}"));
                                }
                            }
                        }
                    }
                }
            }
            let top_msg_count = repeated_bytes(&f, 14).len() as u32;

            // Fetch GetContact (182) best-effort to read ModContact.chatroomAccessType (tag 56 == 2 -> verify required)
            let room_for_contact = room_s.clone();
            let mut require_verify = false;
            if let Ok(cf_resp) = call_cat1_cgi(
                rpc,
                CONTACT_GET_CGI,
                CONTACT_GET_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, 1), p::bytes(3, &sk_string(&room_for_contact)?)]),
                &before_submit,
            )
            .await
            {
                if let Some(first_c) = repeated_bytes(&cf_resp, 3).into_iter().next() {
                    if let Ok(mc) = p::decode(first_c) {
                        let access_type = opt_u32(&mc, 56)?.unwrap_or(0);
                        require_verify = access_type == 2;
                        if chatroom_status == 0 {
                            chatroom_status = opt_u32(&mc, 66)?.unwrap_or(0);
                        }
                    }
                }
            }

            Ok(ChatRoomExtraReply {
                announcement: opt_str(&f, 2)?.filter(|s| !s.is_empty()),
                announcement_editor: opt_str(&f, 4)?.filter(|s| !s.is_empty()),
                announcement_publish_time: opt_u32(&f, 5)?.unwrap_or(0),
                chatroom_status,
                ok: true,
                only_admin_topic: (chatroom_status & 0x8000_0000) != 0,
                require_verify,
                room_tools,
                top_msg_count,
            })
        }
        "only_admin_topic" => {
            let buf = p::message(&[
                p::bytes(1, room_s.as_bytes()),
                p::uint(2, if enabled { 1 } else { 0 }),
            ])?;
            send_oplog_raw(rpc, MOD_ONLY_ADMIN_TOPIC_CMD_ID, buf, before_submit).await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        "todo_alter" => {
            ensure!(!t.is_empty() || !tid.is_empty(), "missing_todo_title_or_id");
            let gen_id = if tid.is_empty() {
                format!("todo_{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0))
            } else {
                tid
            };
            let op_code = if enabled { 0u64 } else { 1u64 };
            let _ = call_cat1_cgi(
                rpc,
                ROOM_TOOLS_ALTER_TODO_CGI,
                ROOM_TOOLS_ALTER_TODO_PATH,
                true,
                Some(1),
                move |state, _| {
                    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
                    let todo = p::message(&[
                        p::bytes(1, gen_id.as_bytes()),
                        p::uint(4, now),
                        p::bytes(6, t.as_bytes()),
                        p::bytes(7, state.own_username.as_bytes()),
                    ])?;
                    Ok(vec![
                        p::bytes(2, room_s.as_bytes()),
                        p::uint(3, op_code),
                        p::bytes(4, &todo),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        "todo_reply" => {
            ensure!(!tid.is_empty(), "missing_todo_id");
            let creator = users.first().cloned().unwrap_or_default();
            let _ = call_cat1_cgi(
                rpc,
                ROOM_TOOLS_REPLY_TODO_CGI,
                ROOM_TOOLS_REPLY_TODO_PATH,
                true,
                Some(1),
                move |state, _| {
                    let c = if creator.is_empty() { state.own_username.as_str() } else { creator.as_str() };
                    Ok(vec![
                        p::bytes(2, room_s.as_bytes()),
                        p::bytes(3, c.as_bytes()),
                        p::bytes(4, tid.as_bytes()),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        "watch_members" => {
            let _ = call_cat1_cgi(
                rpc,
                ALTER_WATCH_MEMBERS_CGI,
                ALTER_WATCH_MEMBERS_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::bytes(2, room_s.as_bytes()),
                        p::uint(3, users.len() as u64),
                    ];
                    for u in &users {
                        let m = p::message(&[p::bytes(1, u.trim().as_bytes())])?;
                        out.push(p::bytes(4, &m));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        "approve_invite" => {
            let target = users.first().cloned().unwrap_or_default();
            ensure!(!tkt.is_empty() && !target.is_empty(), "missing_ticket_or_user");
            let _ = call_cat1_cgi(
                rpc,
                APPROVE_CHATROOM_MEMBER_CGI,
                APPROVE_CHATROOM_MEMBER_PATH,
                false,
                Some(1),
                move |state, _| {
                    Ok(vec![
                        p::bytes(1, room_s.as_bytes()),
                        p::bytes(2, tkt.as_bytes()),
                        p::bytes(3, state.own_username.as_bytes()),
                        p::bytes(4, target.as_bytes()),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        "revoke_qrcode" => {
            ensure!(!qr.is_empty(), "missing_qrcode");
            let _ = call_cat1_cgi(
                rpc,
                REVOKE_CHATROOM_QRCODE_CGI,
                REVOKE_CHATROOM_QRCODE_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, qr.as_bytes()),
                        p::bytes(3, room_s.as_bytes()),
                        p::uint(4, 1),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(ChatRoomExtraReply { ok: true, ..Default::default() })
        }
        _ => anyhow::bail!("unsupported_chatroom_extra_op"),
    }
}

// ============================================================================
// 7. Msg Remind & Batch Revoke (稍后提醒与批量撤回)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MsgRemindItem {
    pub remind_id: String,
    pub trigger_time: u32,
    pub title: String,
    pub desc: String,
    pub chat_name: String,
    pub new_msg_id: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MsgRemindReply {
    pub items: Vec<MsgRemindItem>,
    pub remind_id: Option<String>,
    pub revoked_count: u32,
}

pub async fn msg_remind_clear_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    before_submit: F,
) -> Result<()> {
    let _ = call_cat1_cgi(rpc, CLEAR_REMIND_CGI, CLEAR_REMIND_PATH, true, Some(1), |_, _| Ok(vec![]), before_submit).await?;
    Ok(())
}

// ============================================================================
// 8. Contact Deep Remark (multi-phone oplog; desc & remark image delegate to upstream)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ContactDeepRemarkReply {
    pub card_img_url: Option<String>,
    pub ok: bool,
}

pub async fn contact_mod_phones_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    username: &str,
    phones: &[String],
    before_submit: F,
) -> Result<ContactDeepRemarkReply> {
    let uname = username.trim().to_owned();
    ensure!(!uname.is_empty(), "missing_username");
    let mut list_fields = vec![p::uint(1, phones.len() as u64)];
    for ph in phones {
        let item = p::message(&[p::bytes(1, ph.trim().as_bytes())])?;
        list_fields.push(p::bytes(2, &item));
    }
    let info = p::message(&list_fields)?;
    let buf = p::message(&[p::bytes(1, uname.as_bytes()), p::bytes(2, &info)])?;
    send_oplog_raw(rpc, MOD_PHONE_NUM_LIST_CMD_ID, buf, before_submit).await?;
    Ok(ContactDeepRemarkReply { card_img_url: None, ok: true })
}

// ============================================================================
// 9. SNS Extended (朋友圈分组标签/单条权限/共同回忆/BGM/相册封面)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SnsTagEntry {
    pub tag_id: u64,
    pub tag_name: String,
    pub members: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SnsWithTaItem {
    pub feed_id: String,
    pub username: String,
    pub nickname: String,
    pub create_time: u32,
    pub content_desc: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumb_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SnsBgmItem {
    pub music_id: String,
    pub song_name: String,
    pub singer_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_url: Option<String>,
    pub begin_time: u32,
    #[serde(default)]
    pub lyrics: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SnsExtraReply {
    pub tags: Vec<SnsTagEntry>,
    pub bgm_titles: Vec<String>,
    pub with_ta_count: u32,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_object_id: Option<String>,
    #[serde(default)]
    pub with_ta_items: Vec<SnsWithTaItem>,
    #[serde(default)]
    pub with_ta_has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub with_ta_min_feed_id: Option<String>,
    #[serde(default)]
    pub bgm_items: Vec<SnsBgmItem>,
}

fn decode_sns_with_ta_xml(xml: &str) -> (String, Option<String>) {
    let Ok(doc) = roxmltree::Document::parse(xml) else {
        return (String::new(), None);
    };
    let desc = doc
        .descendants()
        .find(|n| n.tag_name().name() == "contentDesc")
        .and_then(|n| n.text())
        .map(str::trim)
        .unwrap_or("")
        .to_owned();
    let thumb = doc
        .descendants()
        .find(|n| n.tag_name().name() == "thumb")
        .and_then(|n| n.text())
        .map(str::trim)
        .filter(|s| s.starts_with("http://") || s.starts_with("https://"))
        .map(str::to_owned);
    (desc, thumb)
}

pub async fn sns_extra_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    tag_id: Option<u64>,
    tag_name: Option<&str>,
    members: &[String],
    feed_id: Option<u64>,
    op_type: u32,
    username: Option<&str>,
    query: Option<&str>,
    cover_bytes: Option<&[u8]>,
    before_submit: F,
) -> Result<SnsExtraReply> {
    sns_extra_action_ext_guarded(
        rpc,
        op,
        tag_id,
        tag_name,
        members,
        feed_id,
        op_type,
        username,
        query,
        cover_bytes,
        None,
        before_submit,
    )
    .await
}

pub async fn sns_extra_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    tag_id: Option<u64>,
    tag_name: Option<&str>,
    members: &[String],
    feed_id: Option<u64>,
    op_type: u32,
    username: Option<&str>,
    query: Option<&str>,
    cover_bytes: Option<&[u8]>,
    max_feed_id: Option<u64>,
    before_submit: F,
) -> Result<SnsExtraReply> {
    let tname = tag_name.unwrap_or("").trim().to_owned();
    let uname = username.unwrap_or("").trim().to_owned();
    let q = query.unwrap_or("").trim().to_owned();
    let mems = members.to_vec();

    match op {
        "tag_list" => {
            let f = call_cat1_cgi(
                rpc,
                SNS_TAG_LIST_CGI,
                SNS_TAG_LIST_PATH,
                true,
                Some(1),
                |_, _| Ok(vec![p::uint(2, 1)]),
                before_submit,
            )
            .await?;
            let mut tags = Vec::new();
            for tb in repeated_bytes(&f, 5) {
                if let Ok(tf) = p::decode(tb) {
                    let mut list = Vec::new();
                    for mb in repeated_bytes(&tf, 4) {
                        if let Ok(s) = std::str::from_utf8(mb) {
                            if !s.is_empty() {
                                list.push(s.to_owned());
                            }
                        } else if let Ok(mf) = p::decode(mb) {
                            if let Some(s) = opt_str(&mf, 1)? {
                                list.push(s);
                            }
                        }
                    }
                    tags.push(SnsTagEntry {
                        tag_id: opt_u64(&tf, 1)?.unwrap_or(0),
                        tag_name: opt_str(&tf, 2)?.unwrap_or_default(),
                        members: list,
                    });
                }
            }
            Ok(SnsExtraReply { tags, ok: true, ..Default::default() })
        }
        "tag_option" => {
            let opcode = if op_type == 0 { 1 } else { op_type };
            let tid = tag_id.unwrap_or(0);
            let f = call_cat1_cgi(
                rpc,
                SNS_TAG_OPTION_CGI,
                SNS_TAG_OPTION_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![p::uint(2, u64::from(opcode))];
                    if tid != 0 {
                        out.push(p::uint(3, tid));
                    }
                    if !tname.is_empty() {
                        out.push(p::bytes(4, tname.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut tags = Vec::new();
            if let Ok(Some(tb)) = p::optional_data(&f, 2) {
                if let Ok(tf) = p::decode(tb) {
                    tags.push(SnsTagEntry {
                        tag_id: opt_u64(&tf, 1)?.unwrap_or(0),
                        tag_name: opt_str(&tf, 2)?.unwrap_or_default(),
                        members: Vec::new(),
                    });
                }
            }
            Ok(SnsExtraReply { tags, ok: true, ..Default::default() })
        }
        "tag_members" => {
            let tid = tag_id.ok_or_else(|| anyhow::anyhow!("missing_tag_id"))?;
            let opcode = if op_type == 0 { 1 } else { op_type };
            let _ = call_cat1_cgi(
                rpc,
                SNS_TAG_MEMBER_OPTION_CGI,
                SNS_TAG_MEMBER_OPTION_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![
                        p::uint(2, u64::from(opcode)),
                        p::uint(3, tid),
                        p::bytes(4, tname.as_bytes()),
                        p::uint(5, mems.len() as u64),
                        p::uint(7, 1),
                    ];
                    for m in &mems {
                        out.push(p::bytes(6, &sk_string(m.trim())?));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(SnsExtraReply { ok: true, ..Default::default() })
        }
        "object_op" => {
            let fid = feed_id.ok_or_else(|| anyhow::anyhow!("missing_feed_id"))?;
            let otype = if op_type == 0 { 2 } else { op_type };
            let _ = call_cat1_cgi(
                rpc,
                SNS_OBJECT_OP_CGI,
                SNS_OBJECT_OP_PATH,
                true,
                Some(1),
                move |_, _| {
                    let op_msg = p::message(&[p::uint(1, fid), p::uint(2, u64::from(otype))])?;
                    Ok(vec![p::uint(2, 1), p::bytes(3, &op_msg)])
                },
                before_submit,
            )
            .await?;
            Ok(SnsExtraReply { ok: true, ..Default::default() })
        }
        "with_ta" => {
            ensure!(!uname.is_empty(), "missing_username");
            let cursor_fid = max_feed_id.unwrap_or(0);
            let f = call_cat1_cgi(
                rpc,
                SNS_WITH_TA_PAGE_CGI,
                SNS_WITH_TA_PAGE_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![p::bytes(2, uname.as_bytes()), p::uint(4, 20)];
                    if cursor_fid > 0 {
                        out.push(p::uint(3, cursor_fid));
                        out.push(p::uint(5, 1));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut items = Vec::new();
            for ob in repeated_bytes(&f, 2) {
                if let Ok(of) = p::decode(ob) {
                    let fid = opt_u64(&of, 1)?.unwrap_or(0);
                    let u = opt_str(&of, 2)?.unwrap_or_default();
                    let nick = opt_str(&of, 3)?.unwrap_or_default();
                    let ct = opt_u32(&of, 4)?.unwrap_or(0);
                    let xml = p::optional_data(&of, 5)?
                        .and_then(|b| p::unbuffer(b).ok())
                        .and_then(|b| String::from_utf8(b).ok())
                        .unwrap_or_default();
                    let (desc, thumb) = decode_sns_with_ta_xml(&xml);
                    if fid != 0 || !desc.is_empty() || thumb.is_some() {
                        items.push(SnsWithTaItem {
                            feed_id: fid.to_string(),
                            username: u,
                            nickname: nick,
                            create_time: ct,
                            content_desc: desc,
                            thumb_url: thumb,
                        });
                    }
                }
            }
            let min_fid = opt_u64(&f, 4)?
                .filter(|&v| v > 0)
                .map(|v| v.to_string())
                .or_else(|| items.last().map(|i| i.feed_id.clone()));
            let has_more = opt_u32(&f, 5)?.unwrap_or(0) != 0;
            let cnt = items.len() as u32;
            Ok(SnsExtraReply {
                with_ta_count: cnt,
                ok: true,
                with_ta_items: items,
                with_ta_has_more: has_more,
                with_ta_min_feed_id: min_fid,
                ..Default::default()
            })
        }
        "bgm_search" => {
            ensure!(!q.is_empty(), "missing_query");
            let f = call_cat1_cgi(
                rpc,
                SNS_BGM_SEARCH_CGI,
                SNS_BGM_SEARCH_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, 1), p::bytes(3, q.as_bytes())]),
                before_submit,
            )
            .await?;
            let mut titles = Vec::new();
            let mut items = Vec::new();
            for mb in repeated_bytes(&f, 2).into_iter().chain(repeated_bytes(&f, 3)) {
                if let Ok(mf) = p::decode(mb) {
                    let music_id = opt_str(&mf, 1)?.unwrap_or_default();
                    let music_url = opt_str(&mf, 2)?.filter(|s| s.starts_with("http://") || s.starts_with("https://"));
                    let begin_time = opt_u32(&mf, 3)?.unwrap_or(0);
                    let song_name = opt_str(&mf, 4)?.or(opt_str(&mf, 1)?).unwrap_or_default();
                    let singer_name = opt_str(&mf, 5)?.unwrap_or_default();
                    let lyrics = repeated_bytes(&mf, 6)
                        .into_iter()
                        .filter_map(|b| std::str::from_utf8(b).ok().map(|s| s.trim().to_owned()))
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>();
                    if !song_name.is_empty() || music_url.is_some() {
                        if !song_name.is_empty() {
                            titles.push(if singer_name.is_empty() {
                                song_name.clone()
                            } else {
                                format!("{song_name} - {singer_name}")
                            });
                        }
                        items.push(SnsBgmItem {
                            music_id,
                            song_name,
                            singer_name,
                            music_url,
                            begin_time,
                            lyrics,
                        });
                    }
                }
            }
            Ok(SnsExtraReply {
                bgm_titles: titles,
                bgm_items: items,
                ok: true,
                ..Default::default()
            })
        }
        "update_cover" => {
            let data = cover_bytes.ok_or_else(|| anyhow::anyhow!("missing_cover_bytes"))?;
            ensure!(!data.is_empty() && data.len() <= 2 * 1024 * 1024, "invalid_cover_size");
            // ModUserImg: 1=imgType(2=sns cover), 2=imgLen, 3=imgBuf
            let buf = p::message(&[
                p::uint(1, 2),
                p::uint(2, data.len() as u64),
                p::bytes(3, data),
            ])?;
            send_oplog_raw(rpc, MOD_USER_IMG_CMD_ID, buf, before_submit).await?;
            Ok(SnsExtraReply { ok: true, ..Default::default() })
        }
        _ => anyhow::bail!("unsupported_sns_extra_op"),
    }
}

// ============================================================================
// 11. WeRun Extended (步数历史/换封面/隐私/关注)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunHistoryDay {
    pub timestamp: u32,
    pub steps: u32,
    pub rank_desc: String,
    pub like_count: u32,
    pub sport_goal: u32,
    #[serde(default)]
    pub is_like: bool,
    #[serde(default)]
    pub like_list: Vec<crate::ecosystem_ext::WeRunLikeUser>,
}

/// Decode `GetUserHistoryPageResponse` (CGI 4835 `/cgi-bin/mmbiz-bin/rank/getsportrecordhistory`).
pub fn decode_werun_history_resp(raw: &[u8]) -> Result<Vec<WeRunHistoryDay>> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "werun_history_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut history = Vec::new();
    for db in repeated_bytes(&f, 2) {
        if let Ok(df) = p::decode(db) {
            // DailySportRecord tag 2: rankDesc { 1=title, 2=score } (or fallback raw string)
            let mut rank_desc = String::new();
            let mut rank_desc_score: Option<u32> = None;
            if let Some(rd_bytes) = p::optional_data(&df, 2)? {
                if let Ok(rdf) = p::decode(rd_bytes) {
                    if let Some(title) = opt_str(&rdf, 1)? {
                        rank_desc = title;
                    }
                    rank_desc_score = opt_u32(&rdf, 2)?;
                } else if let Ok(raw_s) = std::str::from_utf8(rd_bytes) {
                    rank_desc = raw_s.trim().to_owned();
                }
            }

            // DailySportRecord tag 3: repeated SportRecord { 4=sportName, 5=sportNum, 6=sportUnit, 10=stringSportNum, 11=sportValue }
            let mut sport_steps: Option<u32> = None;
            for sb in repeated_bytes(&df, 3) {
                if let Ok(sf) = p::decode(sb) {
                    let sname = opt_str(&sf, 4)?.unwrap_or_default();
                    let sunit = opt_str(&sf, 6)?.unwrap_or_default();
                    let is_step = sname == "步数"
                        || sname.contains("步数")
                        || sname.eq_ignore_ascii_case("steps")
                        || sunit == "步";
                    let num = opt_u32(&sf, 5)?
                        .or(opt_u32(&sf, 11)?)
                        .or_else(|| {
                            opt_str(&sf, 10)
                                .ok()
                                .flatten()
                                .and_then(|s| s.trim().parse::<u32>().ok())
                        });
                    if let Some(val) = num {
                        if is_step
                            || sport_steps.is_none()
                            || (sport_steps == Some(0) && val > 0)
                        {
                            sport_steps = Some(val);
                            if is_step {
                                break;
                            }
                        }
                    }
                }
            }
            let steps = sport_steps.or(rank_desc_score).unwrap_or(0);

            // DailySportRecord tag 5: repeated likeUserDetail { 1=timestamp, 2=username }
            let mut like_list = Vec::new();
            for lb in repeated_bytes(&df, 5) {
                if let Ok(lf) = p::decode(lb) {
                    if let Some(u) = opt_str(&lf, 2)?
                        .map(|s| s.trim().to_owned())
                        .filter(|s| !s.is_empty())
                    {
                        like_list.push(crate::ecosystem_ext::WeRunLikeUser {
                            username: u,
                            timestamp: opt_u32(&lf, 1)?.unwrap_or(0),
                        });
                    }
                }
            }

            // DailySportRecord tag 7: repeated SportGoal { 4=goal (string) }, fallback scalar
            let mut sport_goal = 0u32;
            for gb in repeated_bytes(&df, 7) {
                if let Ok(gf) = p::decode(gb) {
                    if let Some(goal_str) = opt_str(&gf, 4)? {
                        if let Ok(g) = goal_str.trim().parse::<u32>() {
                            sport_goal = g;
                            break;
                        }
                    }
                }
            }
            if sport_goal == 0 {
                sport_goal = opt_u32(&df, 7)?.unwrap_or(0);
            }

            history.push(WeRunHistoryDay {
                timestamp: opt_u32(&df, 1)?.unwrap_or(0),
                rank_desc,
                steps,
                like_count: opt_u32(&df, 4)?.unwrap_or(0),
                is_like: opt_u32(&df, 6)?.unwrap_or(0) != 0,
                sport_goal,
                like_list,
            });
        }
    }
    Ok(history)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunStepItem {
    pub timestamp: u32,
    pub step: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunExtReply {
    pub history: Vec<WeRunHistoryDay>,
    pub followers: Vec<String>,
    pub ok: bool,
    #[serde(default)]
    pub step_items: Vec<WeRunStepItem>,
}

pub async fn werun_ext_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    username: Option<&str>,
    cover_url: Option<&str>,
    motto: Option<&str>,
    flag: u32,
    follow: bool,
    before_submit: F,
) -> Result<WeRunExtReply> {
    werun_ext_action_ext_guarded(
        rpc,
        op,
        username,
        cover_url,
        motto,
        flag,
        follow,
        None,
        None,
        None,
        before_submit,
    )
    .await
}

pub async fn werun_ext_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    username: Option<&str>,
    cover_url: Option<&str>,
    motto: Option<&str>,
    flag: u32,
    follow: bool,
    begin_time: Option<u32>,
    end_time: Option<u32>,
    step_count: Option<u32>,
    before_submit: F,
) -> Result<WeRunExtReply> {
    let uname = username.unwrap_or("").trim().to_owned();
    let cover = cover_url.unwrap_or("").trim().to_owned();
    let mot = motto.unwrap_or("").trim().to_owned();

    match op {
        "history" => {
            let f = call_cat1_cgi(
                rpc,
                WERUN_HISTORY_CGI,
                WERUN_HISTORY_PATH,
                true,
                Some(1),
                move |state, _| {
                    let target = if uname.is_empty() { state.own_username.as_str() } else { uname.as_str() };
                    Ok(vec![p::bytes(2, target.as_bytes()), boolean(3, true)])
                },
                before_submit,
            )
            .await?;
            let raw = p::message(
                &f.iter()
                    .filter_map(|field| match &field.value {
                        p::Value::Bytes(b) => Some(p::bytes(field.number, b)),
                        p::Value::Varint(v) => Some(p::uint(field.number, *v)),
                        _ => None,
                    })
                    .collect::<Vec<_>>(),
            )?;
            let history = decode_werun_history_resp(&raw)?;
            Ok(WeRunExtReply { history, ok: true, ..Default::default() })
        }
        "step_list" => {
            let now = wechat_protocol::wire::unix_time().unwrap_or(0);
            let et = end_time.unwrap_or(now);
            let bt = begin_time.unwrap_or_else(|| et.saturating_sub(30 * 86_400));
            let f = call_cat1_cgi(
                rpc,
                WERUN_STEP_LIST_CGI,
                WERUN_STEP_LIST_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, u64::from(bt)), p::uint(3, u64::from(et))]),
                before_submit,
            )
            .await?;
            let mut step_items = Vec::new();
            for sb in repeated_bytes(&f, 2) {
                if let Ok(sf) = p::decode(sb) {
                    let ts = opt_u32(&sf, 1)?.unwrap_or(0);
                    let step = opt_u32(&sf, 2)?.unwrap_or(0);
                    if ts > 0 {
                        step_items.push(WeRunStepItem { timestamp: ts, step });
                    }
                }
            }
            Ok(WeRunExtReply { step_items, ok: true, ..Default::default() })
        }
        "upload_step" => {
            let steps = step_count.ok_or_else(|| anyhow::anyhow!("missing_step_count"))?;
            let now = wechat_protocol::wire::unix_time().unwrap_or(0);
            let to_t = end_time.unwrap_or(now);
            let from_t = begin_time.unwrap_or_else(|| to_t.saturating_sub(3600));
            let _ = call_cat1_cgi(
                rpc,
                WERUN_UPLOAD_STEP_CGI,
                WERUN_UPLOAD_STEP_PATH,
                true,
                Some(1),
                move |state, _| {
                    let dev_id = hex::encode(&state.device.device_id);
                    Ok(vec![
                        p::bytes(2, dev_id.as_bytes()),
                        p::bytes(3, b"iPhone"),
                        p::uint(4, u64::from(from_t)),
                        p::uint(5, u64::from(to_t)),
                        p::uint(6, u64::from(steps)),
                        p::bytes(7, b"Asia/Shanghai"),
                        p::bytes(8, b"com.tencent.xin"),
                        p::bytes(9, b"WeChat"),
                        p::uint(10, u64::from(steps)),
                        p::bytes(11, b"iPhone"),
                        p::uint(13, u64::from(steps)),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(WeRunExtReply { ok: true, ..Default::default() })
        }
        "update_cover" => {
            let _ = call_cat1_cgi(
                rpc,
                WERUN_UPDATE_COVER_CGI,
                WERUN_UPDATE_COVER_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = Vec::new();
                    if !cover.is_empty() {
                        out.push(p::bytes(2, cover.as_bytes()));
                    }
                    if !mot.is_empty() {
                        out.push(p::bytes(3, mot.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(WeRunExtReply { ok: true, ..Default::default() })
        }
        "rank_setting" => {
            let _ = call_cat1_cgi(
                rpc,
                WERUN_RANK_SETTING_CGI,
                WERUN_RANK_SETTING_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, 1), p::uint(3, u64::from(flag))]),
                before_submit,
            )
            .await?;
            Ok(WeRunExtReply { ok: true, ..Default::default() })
        }
        "followers" => {
            let f = call_cat1_cgi(rpc, WERUN_FOLLOWERS_CGI, WERUN_FOLLOWERS_PATH, true, Some(1), |_, _| Ok(vec![]), before_submit).await?;
            let mut followers = Vec::new();
            for fb in repeated_bytes(&f, 3) {
                if let Ok(ff) = p::decode(fb) {
                    if let Some(u) = opt_str(&ff, 1)?.filter(|s| !s.is_empty()) {
                        followers.push(u);
                    }
                }
            }
            Ok(WeRunExtReply { followers, ok: true, ..Default::default() })
        }
        "follow" => {
            ensure!(!uname.is_empty(), "missing_username");
            if follow {
                let _ = call_cat1_cgi(
                    rpc,
                    WERUN_ADD_FOLLOW_CGI,
                    WERUN_ADD_FOLLOW_PATH,
                    true,
                    Some(1),
                    move |_, _| Ok(vec![p::bytes(2, uname.as_bytes())]),
                    before_submit,
                )
                .await?;
            } else {
                let _ = call_cat1_cgi(
                    rpc,
                    WERUN_DEL_FOLLOW_CGI,
                    WERUN_DEL_FOLLOW_PATH,
                    true,
                    Some(1),
                    move |_, _| Ok(vec![p::bytes(2, uname.as_bytes())]),
                    before_submit,
                )
                .await?;
            }
            Ok(WeRunExtReply { ok: true, ..Default::default() })
        }
        _ => anyhow::bail!("unsupported_werun_ext_op"),
    }
}

// ============================================================================
// 12. Receipt Address (收货地址增删改查与智能解析)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RcptAddressNode {
    pub id: u32,
    pub name: String,
    pub phone: String,
    pub province: String,
    pub city: String,
    pub district: String,
    pub detail: String,
    pub zipcode: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RcptInfoReply {
    pub addresses: Vec<RcptAddressNode>,
    pub parsed: Option<RcptAddressNode>,
}

fn rcpt_sk(bytes: Option<&[u8]>) -> String {
    bytes.and_then(decode_sk_or_utf8).unwrap_or_default()
}

fn decode_rcpt_node(nb: &[u8]) -> Option<RcptAddressNode> {
    let nf = p::decode(nb).ok()?;
    let g = |t: u32| rcpt_sk(opt_bytes(&nf, t).ok().flatten());
    Some(RcptAddressNode {
        id: opt_u32(&nf, 1).ok().flatten().unwrap_or(0),
        province: g(3),
        city: g(4),
        district: g(5),
        zipcode: g(6),
        detail: g(7),
        name: g(8),
        phone: g(9),
    })
}

fn decode_rcpt_list(fields: &[p::Field], list_tag: u32) -> Vec<RcptAddressNode> {
    let mut out = Vec::new();
    if let Ok(Some(lb)) = p::optional_data(fields, list_tag) {
        if let Ok(lf) = p::decode(lb) {
            for nb in repeated_bytes(&lf, 2) {
                if let Some(node) = decode_rcpt_node(nb) {
                    out.push(node);
                }
            }
        }
    }
    out
}

fn encode_rcpt_node(node: &RcptAddressNode) -> Result<Vec<u8>> {
    // RcptInfoNode fields 2..9 are SKBuiltinString_t sub-messages, not raw strings.
    let mut fields = vec![
        p::bytes(2, &sk_string("CN")?),
        p::bytes(3, &sk_string(node.province.trim())?),
        p::bytes(4, &sk_string(node.city.trim())?),
        p::bytes(5, &sk_string(node.district.trim())?),
        p::bytes(6, &sk_string(node.zipcode.trim())?),
        p::bytes(7, &sk_string(node.detail.trim())?),
        p::bytes(8, &sk_string(node.name.trim())?),
        p::bytes(9, &sk_string(node.phone.trim())?),
    ];
    if node.id != 0 {
        fields.push(p::uint(1, u64::from(node.id)));
    }
    p::message(&fields)
}

pub async fn rcpt_info_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    node: Option<RcptAddressNode>,
    raw_text: Option<&str>,
    before_submit: F,
) -> Result<RcptInfoReply> {
    match op {
        "add" | "update" => {
            let n = node.ok_or_else(|| anyhow::anyhow!("missing_rcpt_node"))?;
            let (cgi, path) = if op == "add" {
                (RCPT_ADD_CGI, RCPT_ADD_PATH)
            } else {
                (RCPT_UPDATE_CGI, RCPT_UPDATE_PATH)
            };
            // Add/UpdateResponse: 1=rcptinfolist, 2=baseResponse
            let f = call_cat1_cgi(
                rpc,
                cgi,
                path,
                true,
                Some(2),
                move |_, _| Ok(vec![p::bytes(2, &encode_rcpt_node(&n)?)]),
                before_submit,
            )
            .await?;
            Ok(RcptInfoReply {
                addresses: decode_rcpt_list(&f, 1),
                parsed: None,
            })
        }
        "remove" => {
            let n = node.ok_or_else(|| anyhow::anyhow!("missing_rcpt_node"))?;
            // RemoveResponse: 2=rcptinfolist, 3=baseResponse
            let f = call_cat1_cgi(
                rpc,
                RCPT_REMOVE_CGI,
                RCPT_REMOVE_PATH,
                true,
                Some(3),
                move |_, _| Ok(vec![p::uint(2, u64::from(n.id))]),
                before_submit,
            )
            .await?;
            Ok(RcptInfoReply {
                addresses: decode_rcpt_list(&f, 2),
                parsed: None,
            })
        }
        "analyse" => {
            let txt = raw_text.unwrap_or("").trim().to_owned();
            ensure!(!txt.is_empty(), "missing_address_text");
            let f = call_cat1_cgi(
                rpc,
                RCPT_ANALYSE_CGI,
                RCPT_ANALYSE_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, txt.as_bytes())]),
                before_submit,
            )
            .await?;
            let parsed = p::optional_data(&f, 2)?.and_then(decode_rcpt_node);
            Ok(RcptInfoReply { addresses: Vec::new(), parsed })
        }
        _ => {
            // QueryResponse: 1=rcptinfolist, 3=baseResponse
            let f = call_cat1_cgi(
                rpc,
                RCPT_QUERY_CGI,
                RCPT_QUERY_PATH,
                true,
                Some(3),
                |_, _| Ok(vec![p::uint(2, 0), p::uint(5, 0)]),
                before_submit,
            )
            .await?;
            Ok(RcptInfoReply {
                addresses: decode_rcpt_list(&f, 1),
                parsed: None,
            })
        }
    }
}

// ============================================================================
// 13. Privacy & Display Switches (勿扰时段/发现页入口/通用隐私开关/批量名单)
// ============================================================================

/// Resolve verified WeChat 8.0.81 `Oplog CmdId=23` (`FunctionSwitch`) `(function_id, switch_value)`
/// pairs from high-level privacy / add-me-way operations.
///
/// In WeChat 8.0.81 (`FunctionSwitchUtil` + `DelaySwitchSettingLogic::processIndividualPrivacySetting`),
/// `switch_value = 1` sets the bit and `switch_value = 2` clears the bit.
/// - `need_verify_friend`: `ModUserInfo.status & 0x20` (`bit == 1` => require verify) => fnId 4, enabled?1:2
/// - `find_by_wechat_id`: `ModUserInfo.pluginSwitch & 0x200` (`bit == 0` => allow) => fnId 25, enabled?2:1
/// - `find_by_phone`: `ModUserInfo.status & 0x200` (`bit == 0` => allow) => fnId 8, enabled?2:1
/// - `find_by_qq`: `ModUserInfo.status & (0x8 | 0x10)` (`bit == 0` => allow) => fnId 2 & 3, enabled?2:1
/// - `add_by_group`: `UserInfoExt.extStatus & 0x1` (`bit == 0` => allow) => fnId 38, enabled?2:1
/// - `add_by_qrcode`: `UserInfoExt.extStatus & 0x2` (`bit == 0` => allow) => fnId 39, enabled?2:1
/// - `add_by_card`: `UserInfoExt.extStatus & 0x4` (`bit == 0` => allow) => fnId 40, enabled?2:1
/// - `add_by_other`: `UserInfoExt.extStatus2 & (1<<47)` (`bit == 0` => allow) => fnId 105, enabled?2:1
/// - `recommend_phone_contacts`: `ModUserInfo.status & 0x100` (`bit == 0` => allow) => fnId 7, enabled?2:1
pub fn resolve_privacy_function_switches(
    op: &str,
    enabled: bool,
    function_id: u32,
) -> Option<Vec<(u32, u64)>> {
    let direct = if enabled { 1u64 } else { 2u64 };
    let inverted = if enabled { 2u64 } else { 1u64 };
    match op {
        "need_verify_friend" => Some(vec![(4, direct)]),
        "find_by_wechat_id" => Some(vec![(25, inverted)]),
        "find_by_phone" => Some(vec![(8, inverted)]),
        "find_by_qq" => Some(vec![(2, inverted), (3, inverted)]),
        "add_by_group" => Some(vec![(38, inverted)]),
        "add_by_qrcode" => Some(vec![(39, inverted)]),
        "add_by_card" => Some(vec![(40, inverted)]),
        "add_by_other" => Some(vec![(105, inverted)]),
        "recommend_phone_contacts" => Some(vec![(7, inverted)]),
        // Discover entrances via DelaySwitchSettingLogic (extStatus bit SET = hidden; SwitchValue 1 = show, 2 = hide)
        "discover_scan" => Some(vec![(43, direct)]),
        "discover_search" => Some(vec![(44, direct)]),
        "discover_appbrand" => Some(vec![(47, direct)]),
        "discover_wesee" => Some(vec![(49, direct)]),
        "discover_finder" => Some(vec![(50, direct)]),
        "discover_finder_live" => Some(vec![(55, direct)]),
        "function_switch" => Some(vec![(function_id, direct)]),
        _ => None,
    }
}

pub async fn privacy_switch_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    enabled: bool,
    function_id: u32,
    bit_mask: u64,
    bit_val: u64,
    begin_min: u32,
    end_min: u32,
    username: Option<&str>,
    before_submit: F,
) -> Result<bool> {
    privacy_switch_action_ext_guarded(
        rpc,
        op,
        enabled,
        function_id,
        bit_mask,
        bit_val,
        begin_min,
        end_min,
        username,
        0,
        "",
        0,
        0,
        before_submit,
    )
    .await
}

pub async fn privacy_switch_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    enabled: bool,
    function_id: u32,
    bit_mask: u64,
    bit_val: u64,
    begin_min: u32,
    end_min: u32,
    username: Option<&str>,
    sns_flag: u32,
    sns_bgimg_id: &str,
    sns_bgobject_id: u64,
    sns_flag_ex: u32,
    before_submit: F,
) -> Result<bool> {
    if let Some(switches) = resolve_privacy_function_switches(op, enabled, function_id) {
        for (fid, val) in switches {
            ensure!(fid > 0, "invalid_function_switch_id");
            let buf = p::message(&[p::uint(1, u64::from(fid)), p::uint(2, val)])?;
            send_oplog_raw(rpc, MOD_FUNCTION_SWITCH_CMD_ID, buf, &before_submit).await?;
        }
        return Ok(true);
    }
    let uname = username.unwrap_or("").trim().to_owned();
    match op {
        "disturb" => {
            let span = p::message(&[p::uint(1, u64::from(begin_min)), p::uint(2, u64::from(end_min))])?;
            let ds = p::message(&[
                p::uint(1, if enabled { 1 } else { 0 }),
                p::bytes(2, &span),
                p::uint(3, 0),
            ])?;
            let buf = p::message(&[p::bytes(1, &ds)])?;
            send_oplog_raw(rpc, MOD_DISTURB_SETTING_CMD_ID, buf, before_submit).await?;
            Ok(true)
        }
        "discover_moments" => {
            let plugin_bit = if bit_mask != 0 { bit_mask } else { 0x8000u64 };
            let is_uninstall = if enabled { 0u64 } else { 1u64 };
            let buf = p::message(&[p::uint(1, plugin_bit), p::uint(2, is_uninstall)])?;
            send_oplog_raw(rpc, MOD_PLUGIN_INSTALL_CMD_ID, buf, before_submit).await?;
            Ok(true)
        }
        "discover_ting" => {
            let mask = if bit_mask != 0 { bit_mask } else { 0x8000u64 };
            let new_flag = if enabled { bit_val & !mask } else { bit_val | mask };
            let buf = p::message(&[p::uint(1, mask), p::uint(2, new_flag)])?;
            send_oplog_raw(rpc, MOD_DISCOVERY_CTRL_CMD_ID, buf, before_submit).await?;
            Ok(true)
        }
        "discovery_flag" => {
            let buf = p::message(&[p::uint(1, bit_mask), p::uint(2, bit_val)])?;
            send_oplog_raw(rpc, MOD_DISCOVERY_CTRL_CMD_ID, buf, before_submit).await?;
            Ok(true)
        }
        "sns_blacklist" | "sns_not_interest" | "social_blacklist" => {
            ensure!(!uname.is_empty(), "missing_username");
            let cmd_id = match op {
                "sns_blacklist" => MOD_SNS_BLACKLIST_CMD_ID,
                "sns_not_interest" => MOD_SNS_NOT_INTEREST_CMD_ID,
                _ => MOD_SOCIAL_BLACKLIST_CMD_ID,
            };
            let buf = p::message(&[p::bytes(1, uname.as_bytes()), p::uint(2, if enabled { 1 } else { 2 })])?;
            send_oplog_raw(rpc, cmd_id, buf, before_submit).await?;
            Ok(true)
        }
        "general_set" => {
            let val = if enabled { "1" } else { "0" };
            let _ = call_cat1_cgi(
                rpc,
                GENERAL_SET_CGI,
                GENERAL_SET_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::uint(2, u64::from(function_id)), p::bytes(3, val.as_bytes())]),
                before_submit,
            )
            .await?;
            Ok(true)
        }
        "sns_recent_scope" => {
            ensure!(matches!(begin_min, 0 | 72 | 720 | 4320), "invalid_sns_recent_hours");
            let new_flag_ex = if begin_min > 0 {
                sns_flag_ex | 0x200
            } else {
                sns_flag_ex & !0x200
            };
            let mut fields = vec![p::uint(1, u64::from(sns_flag))];
            if !sns_bgimg_id.trim().is_empty() {
                fields.push(p::bytes(2, sns_bgimg_id.trim().as_bytes()));
            }
            if sns_bgobject_id != 0 {
                fields.push(p::uint(3, sns_bgobject_id));
            }
            fields.push(p::uint(4, u64::from(new_flag_ex)));
            fields.push(p::uint(5, u64::from(begin_min)));
            let buf = p::message(&fields)?;
            send_oplog_raw(rpc, MOD_SNS_USER_INFO_CMD_ID, buf, before_submit).await?;
            Ok(true)
        }
        _ => anyhow::bail!("unsupported_privacy_switch_op"),
    }
}

// ============================================================================
// 14. Light Tools (语种检测/键盘联想/我的红包封面)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RedPacketCoverSummary {
    pub cover_id: String,
    pub title: String,
    pub thumb_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receive_url: Option<String>,
    #[serde(default)]
    pub remain: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub packet_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub button_text: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LightToolReply {
    pub detected_lang: Option<String>,
    pub suggestions: Vec<String>,
    pub covers: Vec<RedPacketCoverSummary>,
    #[serde(default)]
    pub story: Option<RedPacketStoryInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct RedPacketStoryInfo {
    pub title: String,
    pub logo_url: Option<String>,
    pub description: String,
    pub corp_name: String,
    pub packet_id: String,
    pub action_button_text: Option<String>,
    pub action_url: Option<String>,
    pub same_receive_link: Option<String>,
    pub media_urls: Vec<String>,
}

pub const GET_REDPACKET_STORY_CGI: u16 = 3634;
pub const GET_REDPACKET_STORY_PATH: &str = "/cgi-bin/micromsg-bin/getredpacketstory";

fn cat1_finder_base_req() -> Result<Vec<u8>> {
    let ts = wechat_protocol::wire::unix_time().unwrap_or(0);
    p::message(&[
        p::uint(1, 1),
        p::uint(2, 1),
        p::uint(4, 1),
        p::uint(6, u64::from(ts).saturating_mul(1_000_000).saturating_add(123)),
    ])
}

/// Extract a red-packet cover / story ID from a `receiveUrl` query string or `FinderJumpInfo.extInfo`.
fn extract_packet_id_and_title(
    receive_url: Option<&str>,
    ext_info: Option<&str>,
) -> (Option<String>, Option<String>) {
    let mut packet_id: Option<String> = None;
    let mut ext_title: Option<String> = None;
    if let Some(raw) = ext_info.map(str::trim).filter(|s| s.starts_with('{')) {
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(raw) {
            for key in ["packet_id", "packetId", "cover_id", "coverId", "material_id", "materialId", "uri", "receiveuri"] {
                if let Some(s) = val.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                    packet_id = Some(s.to_owned());
                    break;
                }
            }
            for key in ["title", "name", "corp_name", "corpName"] {
                if let Some(s) = val.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                    ext_title = Some(s.to_owned());
                    break;
                }
            }
        }
    }
    if packet_id.is_none() {
        if let Some(url) = receive_url {
            if let Some((_, query)) = url.split_once('?') {
                for pair in query.split('&') {
                    if let Some((k, v)) = pair.split_once('=') {
                        let k_low = k.to_ascii_lowercase();
                        if matches!(k_low.as_str(), "packet_id" | "packetid" | "cover_id" | "coverid" | "receiveuri" | "uri") {
                            let val = v.trim();
                            if !val.is_empty() {
                                packet_id = Some(val.to_owned());
                                break;
                            }
                        }
                    }
                }
            }
        }
    }
    (packet_id, ext_title)
}

/// Decode `FinderFetchMyRedPacketCoverResponse` (`2 = repeated MyRedPacketSingleCover`).
fn decode_my_red_packet_covers(fields: &[p::Field]) -> Result<Vec<RedPacketCoverSummary>> {
    let mut covers = Vec::new();
    for (idx, cb) in repeated_bytes(fields, 2).into_iter().enumerate() {
        let Ok(cf) = p::decode(cb) else { continue };
        let cover_img_url = opt_str(&cf, 1)?.filter(|s| !s.is_empty());
        let raw_receive_url = opt_str(&cf, 2)?.filter(|s| !s.is_empty());
        let remain = opt_u64(&cf, 3)?.unwrap_or(0) as u32;

        let mut icon_url = None;
        let mut wording = None;
        let mut ext_info = None;
        let mut html5_url = None;
        let mut jump_id = None;
        let mut button_text = None;

        if let Some(jb) = p::optional_data(&cf, 4)? {
            if let Ok(jf) = p::decode(jb) {
                icon_url = opt_str(&jf, 3)?.filter(|s| !s.is_empty());
                wording = opt_str(&jf, 4)?.filter(|s| !s.is_empty());
                ext_info = opt_str(&jf, 6)?.filter(|s| !s.is_empty());
                html5_url = p::optional_data(&jf, 9)?
                    .and_then(|b| p::decode(b).ok())
                    .and_then(|hf| opt_str(&hf, 1).ok().flatten())
                    .filter(|s| !s.is_empty());
                jump_id = opt_str(&jf, 19)?.filter(|s| !s.is_empty());
                button_text = opt_str(&jf, 39)?.filter(|s| !s.is_empty());
            }
        }

        let receive_url = raw_receive_url.or(html5_url);
        let (packet_id, ext_title) = extract_packet_id_and_title(receive_url.as_deref(), ext_info.as_deref());
        let thumb_url = cover_img_url.or(icon_url);
        let title = wording.or(ext_title).unwrap_or_else(|| "视频号红包封面".to_owned());
        let cover_id = packet_id
            .clone()
            .or(jump_id)
            .or_else(|| receive_url.clone())
            .or_else(|| thumb_url.clone())
            .unwrap_or_else(|| format!("cover_{idx}"));

        covers.push(RedPacketCoverSummary {
            cover_id,
            title,
            thumb_url,
            receive_url,
            remain,
            packet_id,
            button_text,
        });
    }
    Ok(covers)
}
fn decode_redpacket_story(info: &[u8]) -> Option<RedPacketStoryInfo> {
    let f = p::decode(info).ok()?;
    let mut media_urls = Vec::new();
    for db in repeated_bytes(&f, 10) {
        if let Ok(df) = p::decode(db) {
            for tag in [2u32, 8, 6] {
                if let Some(u) = opt_str(&df, tag).ok().flatten().filter(|s| s.starts_with("http")) {
                    if !media_urls.contains(&u) {
                        media_urls.push(u);
                    }
                    break;
                }
            }
        }
    }
    Some(RedPacketStoryInfo {
        title: opt_str(&f, 1).ok().flatten().unwrap_or_default(),
        logo_url: opt_str(&f, 2).ok().flatten().filter(|s| !s.is_empty()),
        description: opt_str(&f, 4).ok().flatten().unwrap_or_default(),
        corp_name: opt_str(&f, 9).ok().flatten().unwrap_or_default(),
        packet_id: opt_str(&f, 15).ok().flatten().unwrap_or_default(),
        action_button_text: opt_str(&f, 17).ok().flatten().filter(|s| !s.is_empty()),
        action_url: opt_str(&f, 12).ok().flatten().filter(|s| !s.is_empty()),
        same_receive_link: opt_str(&f, 22).ok().flatten().filter(|s| !s.is_empty()),
        media_urls,
    })
}

pub async fn light_tool_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    text: Option<&str>,
    before_submit: F,
) -> Result<LightToolReply> {
    let txt = text.unwrap_or("").trim().to_owned();
    match op {
        "keyboard_sug" => {
            ensure!(!txt.is_empty(), "missing_query");
            let f = call_cat1_cgi(
                rpc,
                KEYBOARD_SUG_CGI,
                KEYBOARD_SUG_PATH,
                false,
                Some(1),
                move |_, _| Ok(vec![p::bytes(1, txt.as_bytes()), p::uint(3, 1)]),
                before_submit,
            )
            .await?;
            let mut suggestions = Vec::new();
            for sb in repeated_bytes(&f, 3) {
                if let Ok(s) = std::str::from_utf8(sb) {
                    if !s.trim().is_empty() {
                        suggestions.push(s.trim().to_owned());
                    }
                } else if let Ok(sf) = p::decode(sb) {
                    if let Some(s) = opt_str(&sf, 1)?.filter(|v| !v.is_empty()) {
                        suggestions.push(s);
                    }
                }
            }
            Ok(LightToolReply {
                detected_lang: None,
                suggestions,
                covers: Vec::new(),
                story: None,
            })
        }
        "redpacket_covers" => {
            let f = call_cat1_cgi(
                rpc,
                MY_REDPACKET_COVER_CGI,
                MY_REDPACKET_COVER_PATH,
                true,
                Some(1),
                move |state, _| {
                    Ok(vec![
                        p::bytes(2, &cat1_finder_base_req()?),
                        p::bytes(3, state.own_username.as_bytes()),
                    ])
                },
                before_submit,
            )
            .await?;
            let covers = decode_my_red_packet_covers(&f)?;
            Ok(LightToolReply {
                detected_lang: None,
                suggestions: Vec::new(),
                covers,
                story: None,
            })
        }
        "redpacket_story" => {
            ensure!(!txt.is_empty(), "missing_packet_id");
            let f = call_cat1_cgi(
                rpc,
                GET_REDPACKET_STORY_CGI,
                GET_REDPACKET_STORY_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, txt.as_bytes())]),
                before_submit,
            )
            .await?;
            let story = p::optional_data(&f, 2)?.and_then(decode_redpacket_story);
            Ok(LightToolReply {
                detected_lang: None,
                suggestions: Vec::new(),
                covers: Vec::new(),
                story,
            })
        }
        _ => anyhow::bail!("unsupported_light_tool_op"),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WebTranslateH5Reply {
    pub targets: Vec<String>,
    pub status: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brand_wording: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_lang: Option<String>,
}

pub fn decode_web_translate_h5_resp(raw: &[u8]) -> Result<WebTranslateH5Reply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "web_translate_h5_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::VoiceTranslate, &f)?;
    let targets = repeated_bytes(&f, 3)
        .into_iter()
        .filter_map(|b| std::str::from_utf8(b).ok().map(str::to_owned))
        .collect();
    Ok(WebTranslateH5Reply {
        targets,
        status: opt_i32(&f, 4)?.unwrap_or(0),
        brand_wording: opt_str(&f, 5)?,
        to_lang: opt_str(&f, 6)?,
    })
}

pub async fn web_translate_h5_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    url: &str,
    sources: &[String],
    from_lang: &str,
    to_lang: &str,
    before_submit: F,
) -> Result<WebTranslateH5Reply> {
    ensure!(!sources.is_empty() && sources.len() <= 200, "invalid_translate_sources");
    let url_s = url.trim().to_owned();
    let fl = if from_lang.trim().is_empty() { "auto" } else { from_lang.trim() }.to_owned();
    let tl = if to_lang.trim().is_empty() { "zh_CN" } else { to_lang.trim() }.to_owned();
    let src_list: Vec<String> = sources
        .iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect();
    ensure!(!src_list.is_empty(), "empty_translate_sources");

    let f = call_cat1_cgi(
        rpc,
        WEB_TRANSLATION_H5_CGI,
        WEB_TRANSLATION_H5_PATH,
        true,
        Some(1),
        move |_, _| {
            let mut fields = vec![
                p::uint(2, src_list.len() as u64),
            ];
            for s in &src_list {
                fields.push(p::bytes(3, s.as_bytes()));
            }
            fields.push(p::bytes(4, fl.as_bytes()));
            fields.push(p::bytes(5, tl.as_bytes()));
            fields.push(p::uint(6, 1));
            if !url_s.is_empty() {
                fields.push(p::bytes(7, url_s.as_bytes()));
            }
            Ok(fields)
        },
        before_submit,
    )
    .await?;
    let raw = p::message(
        &f.iter()
            .filter_map(|field| match &field.value {
                p::Value::Bytes(b) => Some(p::bytes(field.number, b)),
                p::Value::Varint(v) => Some(p::uint(field.number, *v)),
                _ => None,
            })
            .collect::<Vec<_>>(),
    )?;
    decode_web_translate_h5_resp(&raw)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BizListenArticleReply {
    pub ok: bool,
    pub fallback_tts: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
}

fn find_first_audio_or_listen_id(fields: &[p::Field]) -> (Option<String>, Option<String>) {
    let mut audio_url = None;
    let mut listen_id = None;
    for f in fields {
        if let p::Value::Bytes(b) = &f.value {
            if let Ok(s) = std::str::from_utf8(b) {
                let t = s.trim();
                if audio_url.is_none()
                    && (t.starts_with("http://") || t.starts_with("https://"))
                    && !t.contains("mp.weixin.qq.com/s")
                {
                    audio_url = Some(t.to_owned());
                } else if listen_id.is_none()
                    && f.number == 1
                    && !t.is_empty()
                    && t.len() <= 128
                    && !t.contains(' ')
                    && t.is_ascii()
                {
                    listen_id = Some(t.to_owned());
                }
            }
            if audio_url.is_none() {
                if let Ok(sub) = p::decode(b) {
                    let (a, l) = find_first_audio_or_listen_id(&sub);
                    if audio_url.is_none() { audio_url = a; }
                    if listen_id.is_none() { listen_id = l; }
                }
            }
        }
    }
    (audio_url, listen_id)
}

pub async fn biz_listen_article_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    url: &str,
    before_submit: F,
) -> Result<BizListenArticleReply> {
    let url_s = url.trim().to_owned();
    ensure!(
        url_s.starts_with("http://") || url_s.starts_with("https://"),
        "invalid_article_url"
    );
    let mut reply = BizListenArticleReply {
        ok: true,
        fallback_tts: true,
        ..Default::default()
    };

    let url_init = url_s.clone();
    if let Ok(f) = call_cat1_cgi(
        rpc,
        BIZ_LISTEN_AUDIO_INIT_CGI,
        BIZ_LISTEN_AUDIO_INIT_PATH,
        true,
        Some(1),
        move |_, _| Ok(vec![p::bytes(2, url_init.as_bytes())]),
        &before_submit,
    )
    .await
    {
        let (audio, lid) = find_first_audio_or_listen_id(&f);
        reply.audio_url = audio;
        reply.listen_id = lid;
    }

    if reply.audio_url.is_none() {
        let url_ctx = url_s.clone();
        if let Ok(itf) = call_cat1_cgi(
            rpc,
            crate::ecosystem_ext::TING_LISTEN_ITEM_CGI,
            crate::ecosystem_ext::TING_LISTEN_ITEM_PATH,
            true,
            Some(1),
            move |_, _| {
                let art = p::message(&[p::bytes(1, url_ctx.as_bytes())])?;
                let ctx = p::message(&[
                    p::uint(2, 3),
                    p::bytes(24, url_ctx.as_bytes()),
                    p::bytes(102, &art),
                ])?;
                Ok(vec![p::uint(3, 1), p::uint(5, 1), p::bytes(8, &ctx)])
            },
            &before_submit,
        )
        .await
        {
            for rb in repeated_bytes(&itf, 2) {
                if let Ok(rf) = p::decode(rb) {
                    if reply.listen_id.is_none() {
                        reply.listen_id = opt_str(&rf, 1)?;
                    }
                    if reply.title.is_none() {
                        reply.title = opt_str(&rf, 13)?;
                    }
                    if let Ok(Some(ab)) = p::optional_data(&rf, 102) {
                        if let Ok(af) = p::decode(ab) {
                            if reply.audio_url.is_none() {
                                reply.audio_url = opt_str(&af, 2)?
                                    .filter(|s| s.starts_with("http://") || s.starts_with("https://"));
                            }
                            if reply.title.is_none() {
                                reply.title = opt_str(&af, 3)?;
                            }
                        }
                    }
                    if reply.audio_url.is_some() {
                        break;
                    }
                }
            }
        }
    }

    if reply.audio_url.is_none() {
        if let Some(ref lid) = reply.listen_id {
            let lid_play = lid.clone();
            if let Ok(pf) = call_cat1_cgi(
                rpc,
                crate::ecosystem_ext::TING_PLAY_CGI,
                crate::ecosystem_ext::TING_PLAY_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, lid_play.as_bytes()), p::uint(5, 1)]),
                &before_submit,
            )
            .await
            {
                reply.audio_url = opt_str(&pf, 2)?
                    .filter(|s| s.starts_with("http://") || s.starts_with("https://"));
            }
        }
    }

    if let Some(ref lid) = reply.listen_id {
        let lid_asr = lid.clone();
        if let Ok(af) = call_cat1_cgi(
            rpc,
            BIZ_LISTEN_ASR_CGI,
            BIZ_LISTEN_ASR_PATH,
            true,
            Some(1),
            move |_, _| Ok(vec![p::bytes(2, lid_asr.as_bytes())]),
            &before_submit,
        )
        .await
        {
            reply.summary = opt_str(&af, 6)?.or(opt_str(&af, 5)?);
        }
    }

    reply.fallback_tts = reply.audio_url.is_none();
    Ok(reply)
}

// ============================================================================
// 15. Contact friend permissions (朋友权限: 仅聊天 / 不让他看 / 不看他)
// ============================================================================

const CONTACT_GET_CGI: u16 = 182;
const CONTACT_GET_PATH: &str = "/cgi-bin/micromsg-bin/getcontact";
const CONTACT_BATCH_MOD_TYPE_CGI: u16 = 3990;
const CONTACT_BATCH_MOD_TYPE_PATH: &str = "/cgi-bin/micromsg-bin/batchmodcontacttype";
const PRIVACY_MASK_BLOCKED: u64 = 0x8;
const PRIVACY_MASK_CHATS_ONLY: u64 = 0x800000;
const PRIVACY_MASK_HIDE_MY_POSTS: u64 = 0x100;
const PRIVACY_MASK_HIDE_THEIR_POSTS: u64 = 0x10000;
const SNS_OUTSIDER_TAG_ID: u64 = 4;
const SNS_BLACKLIST_TAG_ID: u64 = 5;

/// Validate `BatchModContactTypeResponse` and return the list of `modType` masks that failed (`ret != 0`).
/// If the server returns `BaseResponse.Ret == 0` with an empty `resInfoList` while changes were requested,
/// return all `expected_masks` so the caller falls back instead of treating it as a silent success.
fn validate_batch_mod_contact_type_response(fields: &[p::Field], expected_masks: &[u64]) -> Result<Vec<u64>> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    let res_items = repeated_bytes(fields, 3);
    if !expected_masks.is_empty() && res_items.is_empty() {
        return Ok(expected_masks.to_vec());
    }
    let mut failed_masks = Vec::new();
    for rb in res_items {
        let Ok(rf) = p::decode(rb) else {
            return Ok(expected_masks.to_vec());
        };
        let ret = opt_i32(&rf, 1)?.unwrap_or(0);
        if ret != 0 {
            let mod_type = p::optional_data(&rf, 2)?
                .and_then(|mb| p::decode(mb).ok())
                .and_then(|mf| opt_u64(&mf, 2).ok().flatten())
                .unwrap_or(0);
            if mod_type == 0 {
                return Ok(expected_masks.to_vec());
            }
            if !failed_masks.contains(&mod_type) {
                failed_masks.push(mod_type);
            }
        }
    }
    Ok(failed_masks)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContactPrivacyState {
    pub username: String,
    pub chats_only: bool,
    pub hide_my_posts: bool,
    pub hide_their_posts: bool,
    #[serde(default)]
    pub blocked: bool,
    pub bit_val: u64,
    pub bit_mask: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ContactPrivacyBatchReply {
    pub contacts: Vec<ContactPrivacyState>,
    #[serde(default)]
    pub sns_outsider_users: Vec<String>,
    #[serde(default)]
    pub sns_blacklist_users: Vec<String>,
}

impl ContactPrivacyState {
    fn from_bits(username: &str, bit_val: u64, bit_mask: u64) -> Self {
        Self {
            username: username.to_owned(),
            chats_only: bit_val & PRIVACY_MASK_CHATS_ONLY != 0,
            hide_my_posts: bit_val & PRIVACY_MASK_HIDE_MY_POSTS != 0,
            hide_their_posts: bit_val & PRIVACY_MASK_HIDE_THEIR_POSTS != 0,
            blocked: bit_val & PRIVACY_MASK_BLOCKED != 0,
            bit_val,
            bit_mask,
        }
    }
}

pub async fn contact_privacy_get_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    username: &str,
    before_submit: F,
) -> Result<ContactPrivacyState> {
    let user = username.trim().to_owned();
    ensure!(!user.is_empty() && user.len() <= 128 && !user.chars().any(char::is_whitespace), "invalid_username");
    let user_req = user.clone();
    let raw = call_cgi_ios_first(
        rpc,
        move |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::uint(2, 1),
                p::bytes(3, &sk_string(&user_req)?),
            ])?;
            Ok((CONTACT_GET_CGI, Cow::Borrowed(CONTACT_GET_PATH), req))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(raw.to_vec())
        },
        &before_submit,
    )
    .await?;
    let f = p::decode(&raw)?;
    let first = repeated_bytes(&f, 3)
        .into_iter()
        .next()
        .ok_or_else(|| anyhow::anyhow!("contact_not_found"))?;
    let cf = p::decode(first)?;
    let bit_mask = opt_u64(&cf, 7).ok().flatten().unwrap_or(0);
    let mut bit_val = opt_u64(&cf, 8).ok().flatten().unwrap_or(0);

    // Best-effort check of SnsTag system groups: 4 (Outsider = "不让他看") & 5 (Blacklist = "不看他")
    if let Ok(tags_reply) = sns_extra_action_guarded(rpc, "tag_list", None, None, &[], None, 0, None, None, None, &before_submit).await {
        if tags_reply.tags.iter().any(|t| t.tag_id == SNS_OUTSIDER_TAG_ID && t.members.iter().any(|m| m == &user)) {
            bit_val |= PRIVACY_MASK_HIDE_MY_POSTS;
        }
        if tags_reply.tags.iter().any(|t| t.tag_id == SNS_BLACKLIST_TAG_ID && t.members.iter().any(|m| m == &user)) {
            bit_val |= PRIVACY_MASK_HIDE_THEIR_POSTS;
        }
    }

    Ok(ContactPrivacyState::from_bits(&user, bit_val, bit_mask))
}

/// Batch-read friend permission bits (`chats_only`, `hide_my_posts`, `hide_their_posts`, `blocked`)
/// directly from the WeChat server using `SnsTagList` (system groups 4 & 5) + chunked `GetContact`.
pub async fn contact_privacy_batch_get_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    usernames: &[String],
    before_submit: F,
) -> Result<ContactPrivacyBatchReply> {
    let mut sns_outsider_users = Vec::new();
    let mut sns_blacklist_users = Vec::new();
    if let Ok(tags_reply) = sns_extra_action_guarded(
        rpc,
        "tag_list",
        None,
        None,
        &[],
        None,
        0,
        None,
        None,
        None,
        &before_submit,
    )
    .await
    {
        for tag in tags_reply.tags {
            if tag.tag_id == SNS_OUTSIDER_TAG_ID {
                sns_outsider_users = tag.members;
            } else if tag.tag_id == SNS_BLACKLIST_TAG_ID {
                sns_blacklist_users = tag.members;
            }
        }
    }
    let outsider_set: std::collections::HashSet<&str> =
        sns_outsider_users.iter().map(String::as_str).collect();
    let blacklist_set: std::collections::HashSet<&str> =
        sns_blacklist_users.iter().map(String::as_str).collect();

    let mut unique = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for raw_u in usernames {
        let u = raw_u.trim();
        if u.is_empty()
            || u.len() > 128
            || u.chars().any(char::is_whitespace)
            || u.ends_with("@chatroom")
            || u.ends_with("@im.chatroom")
            || u.ends_with("@openim")
        {
            continue;
        }
        if seen.insert(u.to_owned()) {
            unique.push(u.to_owned());
            if unique.len() >= 400 {
                break;
            }
        }
    }

    let mut contacts = Vec::new();
    for chunk in unique.chunks(20) {
        let chunk_vec = chunk.to_vec();
        let raw = match call_cgi_ios_first(
            rpc,
            move |state, ios| {
                let mut fields = vec![
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::uint(2, chunk_vec.len() as u64),
                ];
                for u in &chunk_vec {
                    fields.push(p::bytes(3, &sk_string(u)?));
                }
                Ok((CONTACT_GET_CGI, Cow::Borrowed(CONTACT_GET_PATH), p::message(&fields)?))
            },
            |_, raw| {
                ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
                let f = p::decode(raw)?;
                check_base_response(ExtensionService::Ecosystem, &f)?;
                Ok(raw.to_vec())
            },
            &before_submit,
        )
        .await
        {
            Ok(r) => r,
            Err(_) => continue,
        };
        let Ok(f) = p::decode(&raw) else { continue };
        for item in repeated_bytes(&f, 3) {
            let Ok(cf) = p::decode(item) else { continue };
            let uname = match p::optional_data(&cf, 1).ok().flatten() {
                Some(ub) => p::decode(ub)
                    .ok()
                    .and_then(|uf| opt_str(&uf, 1).ok().flatten())
                    .or_else(|| std::str::from_utf8(ub).ok().map(str::to_owned))
                    .unwrap_or_default(),
                None => String::new(),
            };
            if uname.is_empty() {
                continue;
            }
            let bit_mask = opt_u64(&cf, 7).ok().flatten().unwrap_or(0);
            let mut bit_val = opt_u64(&cf, 8).ok().flatten().unwrap_or(0);
            if outsider_set.contains(uname.as_str()) {
                bit_val |= PRIVACY_MASK_HIDE_MY_POSTS;
            }
            if blacklist_set.contains(uname.as_str()) {
                bit_val |= PRIVACY_MASK_HIDE_THEIR_POSTS;
            }
            contacts.push(ContactPrivacyState::from_bits(&uname, bit_val, bit_mask));
        }
    }

    Ok(ContactPrivacyBatchReply {
        contacts,
        sns_outsider_users,
        sns_blacklist_users,
    })
}

pub async fn contact_privacy_set_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    username: &str,
    chats_only: bool,
    hide_my_posts: bool,
    hide_their_posts: bool,
    before_submit: F,
) -> Result<ContactPrivacyState> {
    let user = username.trim().to_owned();
    ensure!(!user.is_empty() && user.len() <= 128 && !user.chars().any(char::is_whitespace), "invalid_username");
    let current = contact_privacy_get_guarded(rpc, &user, &before_submit).await.ok();
    let desired = [
        (PRIVACY_MASK_CHATS_ONLY, chats_only, MOD_SOCIAL_BLACKLIST_CMD_ID),
        (PRIVACY_MASK_HIDE_MY_POSTS, hide_my_posts, MOD_SNS_BLACKLIST_CMD_ID),
        (PRIVACY_MASK_HIDE_THEIR_POSTS, hide_their_posts, MOD_SNS_NOT_INTEREST_CMD_ID),
    ];
    let changed: Vec<(u64, bool, u32)> = desired
        .iter()
        .copied()
        .filter(|(mask, want, _)| match &current {
            Some(c) => ((c.bit_val & mask) != 0) != *want,
            None => true,
        })
        .collect();
    if !changed.is_empty() {
        let expected_masks: Vec<u64> = changed.iter().map(|(m, _, _)| *m).collect();
        let items: Vec<Vec<u8>> = changed
            .iter()
            .map(|(mask, want, _)| {
                p::message(&[
                    p::bytes(1, user.as_bytes()),
                    p::uint(2, *mask),
                    p::uint(3, if *want { 1 } else { 2 }),
                ])
            })
            .collect::<Result<_>>()?;
        let batch = call_cgi_ios_first(
            rpc,
            |state, ios| {
                let mut fields = vec![
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::uint(2, items.len() as u64),
                ];
                fields.extend(items.iter().map(|i| p::bytes(3, i)));
                Ok((
                    CONTACT_BATCH_MOD_TYPE_CGI,
                    Cow::Borrowed(CONTACT_BATCH_MOD_TYPE_PATH),
                    p::message(&fields)?,
                ))
            },
            |_, raw| {
                ensure!(raw.len() <= MAX_MESSAGE_BYTES, "batch_mod_contact_too_large");
                let f = p::decode(raw)?;
                validate_batch_mod_contact_type_response(&f, &expected_masks)
            },
            &before_submit,
        )
        .await;
        let fallback_items: Vec<(u64, bool, u32)> = match batch {
            Ok(failed_masks) if failed_masks.is_empty() => Vec::new(),
            Ok(failed_masks) => changed
                .iter()
                .copied()
                .filter(|(m, _, _)| failed_masks.contains(m))
                .collect(),
            Err(_) => changed.clone(),
        };
        for (mask, want, cmd) in fallback_items {
            if mask == PRIVACY_MASK_HIDE_THEIR_POSTS || mask == PRIVACY_MASK_HIDE_MY_POSTS {
                let tag_id = if mask == PRIVACY_MASK_HIDE_THEIR_POSTS {
                    SNS_BLACKLIST_TAG_ID
                } else {
                    SNS_OUTSIDER_TAG_ID
                };
                let opcode = if want { 1u64 } else { 2u64 };
                let u_req = user.clone();
                let tag_res = call_cat1_cgi(
                    rpc,
                    SNS_TAG_MEMBER_OPTION_CGI,
                    SNS_TAG_MEMBER_OPTION_PATH,
                    true,
                    Some(1),
                    move |_, _| {
                        Ok(vec![
                            p::uint(2, opcode),
                            p::uint(3, tag_id),
                            p::bytes(4, b""),
                            p::uint(5, 1),
                            p::bytes(6, &sk_string(&u_req)?),
                            p::uint(7, 8),
                        ])
                    },
                    &before_submit,
                )
                .await;
                if tag_res.is_ok() {
                    continue;
                }
            }
            let buf = p::message(&[p::bytes(1, user.as_bytes()), p::uint(2, if want { 1 } else { 2 })])?;
            send_oplog_raw(rpc, cmd, buf, &before_submit).await?;
        }
    }
    match contact_privacy_get_guarded(rpc, &user, &before_submit).await {
        Ok(state) => Ok(state),
        Err(_) => {
            let mut bit_val = current.as_ref().map(|c| c.bit_val).unwrap_or(0);
            for (mask, want, _) in desired {
                if want {
                    bit_val |= mask;
                } else {
                    bit_val &= !mask;
                }
            }
            Ok(ContactPrivacyState::from_bits(&user, bit_val, current.map(|c| c.bit_mask).unwrap_or(0)))
        }
    }
}

// ============================================================================
// 16. MassSend, ForcePush, FacingChatRoom, RadarSearch, MobileContacts, FavInfo, SubscribeMsg, InvoiceTitle
// ============================================================================

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MassSendReply {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_msg_id: Option<String>,
    pub sent_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

pub async fn mass_send_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    to_usernames: &[String],
    text: &str,
    image_bytes: Option<&[u8]>,
    before_submit: F,
) -> Result<MassSendReply> {
    let users: Vec<String> = to_usernames
        .iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && s.len() <= 128 && !s.chars().any(char::is_whitespace))
        .collect();
    ensure!(!users.is_empty() && users.len() <= 500, "invalid_mass_send_recipients");

    let (msg_type, payload): (u32, Vec<u8>) = if let Some(img) = image_bytes.filter(|b| !b.is_empty()) {
        ensure!(img.len() <= 5 * 1024 * 1024, "mass_send_image_too_large");
        (3, img.to_vec())
    } else {
        let clean = text.trim();
        ensure!(!clean.is_empty() && clean.len() <= 8192, "empty_mass_send_text");
        (1, clean.as_bytes().to_vec())
    };

    let to_list = users.join(";");
    let to_list_md5 = hex::encode(wechat_protocol::crypto::md5(to_list.as_bytes()));
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let client_id = format!("mass_{now_ms}_{}", users.len());
    let total_len = payload.len();
    let chunk_size = 32 * 1024usize;
    let mut start_pos = 0usize;
    let mut new_msg_id = None;

    while start_pos < total_len {
        let end_pos = (start_pos + chunk_size).min(total_len);
        let chunk = payload[start_pos..end_pos].to_vec();
        let tl = to_list.clone();
        let md5_c = to_list_md5.clone();
        let cid = client_id.clone();
        let count = users.len() as u64;
        let f = call_cat1_cgi(
            rpc,
            MASS_SEND_CGI,
            MASS_SEND_PATH,
            true,
            Some(1),
            move |_, _| {
                Ok(vec![
                    p::bytes(2, tl.as_bytes()),
                    p::bytes(3, md5_c.as_bytes()),
                    p::bytes(4, cid.as_bytes()),
                    p::uint(5, u64::from(msg_type)),
                    p::uint(6, 0),
                    p::bytes(7, &p::buffer(&chunk)),
                    p::uint(8, start_pos as u64),
                    p::uint(9, total_len as u64),
                    p::uint(15, count),
                    p::uint(17, 0),
                ])
            },
            &before_submit,
        )
        .await?;
        if let Some(id) = opt_u64(&f, 5)?.filter(|&v| v > 0) {
            new_msg_id = Some(id.to_string());
        }
        start_pos = end_pos;
    }

    Ok(MassSendReply {
        ok: true,
        new_msg_id,
        sent_count: users.len(),
        detail: None,
    })
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ForcePushItemSummary {
    pub force_push_id: String,
    pub create_time: u32,
    pub expired_time: u32,
    pub desc: String,
    pub user_icon: String,
    pub username: String,
    pub extinfo: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ForcePushReply {
    pub ok: bool,
    #[serde(default)]
    pub items: Vec<ForcePushItemSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

pub fn decode_force_push_list_resp(fields: &[p::Field]) -> Result<Vec<ForcePushItemSummary>> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    let mut items = Vec::new();
    for raw_item in repeated_bytes(fields, 2) {
        if let Ok(fi) = p::decode(raw_item) {
            let force_push_id = opt_str(&fi, 1)?.unwrap_or_default();
            let username = opt_str(&fi, 6)?.unwrap_or_default();
            if !force_push_id.is_empty() || !username.is_empty() {
                items.push(ForcePushItemSummary {
                    force_push_id,
                    create_time: opt_u32(&fi, 2)?.unwrap_or(0),
                    expired_time: opt_u32(&fi, 3)?.unwrap_or(0),
                    desc: opt_str(&fi, 4)?.unwrap_or_default(),
                    user_icon: opt_str(&fi, 5)?.unwrap_or_default(),
                    username,
                    extinfo: opt_str(&fi, 7)?.unwrap_or_default(),
                });
            }
        }
    }
    Ok(items)
}

pub async fn force_push_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    action: &str,
    username: Option<&str>,
    force_push_id: Option<&str>,
    duration_secs: Option<i32>,
    desc: Option<&str>,
    before_submit: F,
) -> Result<ForcePushReply> {
    let op = action.trim();
    match op {
        "list" => {
            let f = call_cat1_cgi(
                rpc,
                GET_FORCE_PUSH_CGI,
                GET_FORCE_PUSH_PATH,
                true,
                Some(1),
                |_, _| Ok(vec![]),
                before_submit,
            )
            .await?;
            let items = decode_force_push_list_resp(&f)?;
            Ok(ForcePushReply { ok: true, items, detail: None })
        }
        "add" => {
            let uname = username.map(str::trim).filter(|s| !s.is_empty()).unwrap_or("");
            let fpid = force_push_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{uname}@wxid_forcepush"));
            ensure!(!fpid.is_empty() && fpid != "@wxid_forcepush", "missing_force_push_target");
            let end_diff = duration_secs.unwrap_or(10_800).clamp(60, 86_400);
            let mut fields = vec![p::bytes(1, fpid.as_bytes()), p::int32(2, end_diff)];
            if let Some(d) = desc.map(str::trim).filter(|s| !s.is_empty()) {
                fields.push(p::bytes(3, d.as_bytes()));
            }
            let buf = p::message(&fields)?;
            send_oplog_raw(rpc, ADD_FORCE_PUSH_CMD_ID, buf, before_submit).await?;
            Ok(ForcePushReply { ok: true, items: Vec::new(), detail: Some(fpid) })
        }
        "remove" => {
            let uname = username.map(str::trim).filter(|s| !s.is_empty()).unwrap_or("");
            let fpid = force_push_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{uname}@wxid_forcepush"));
            ensure!(!fpid.is_empty() && fpid != "@wxid_forcepush", "missing_force_push_id");
            let buf = p::message(&[p::bytes(1, fpid.as_bytes())])?;
            send_oplog_raw(rpc, DEL_FORCE_PUSH_CMD_ID, buf, before_submit).await?;
            Ok(ForcePushReply { ok: true, items: Vec::new(), detail: Some(fpid) })
        }
        _ => anyhow::bail!("unsupported_force_push_op"),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FacingMemberSummary {
    pub username: String,
    pub nickname: String,
    pub small_img_url: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FacingChatRoomReply {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ticket: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chatroom_name: Option<String>,
    #[serde(default)]
    pub members: Vec<FacingMemberSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

pub fn decode_facing_chatroom_resp(fields: &[p::Field]) -> Result<FacingChatRoomReply> {
    check_base_response(ExtensionService::GroupAdvanced, fields)?;
    let ticket = opt_str(fields, 2)?;
    let chatroom_name = opt_str(fields, 5)?;
    let mut members = Vec::new();
    for mb in repeated_bytes(fields, 4) {
        if let Ok(mf) = p::decode(mb) {
            let username = opt_str(&mf, 1)?.unwrap_or_default();
            let nickname = opt_str(&mf, 2)?.unwrap_or_default();
            let small_img_url = opt_str(&mf, 3)?.unwrap_or_default();
            if !username.is_empty() || !nickname.is_empty() {
                members.push(FacingMemberSummary { username, nickname, small_img_url });
            }
        }
    }
    Ok(FacingChatRoomReply { ok: true, ticket, chatroom_name, members, detail: None })
}

pub async fn facing_chatroom_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op_code: u32,
    password: &str,
    longitude: f32,
    latitude: f32,
    precision: Option<i32>,
    ticket: Option<&str>,
    before_submit: F,
) -> Result<FacingChatRoomReply> {
    let pw = password.trim().to_owned();
    if op_code != 2 {
        ensure!(pw.len() == 4 && pw.bytes().all(|b| b.is_ascii_digit()), "invalid_facing_pin");
    }
    let prec = precision.unwrap_or(50);
    let tkt = ticket.map(str::trim).unwrap_or("").to_owned();
    let f = call_cat1_cgi(
        rpc,
        FACING_CREATE_CHATROOM_CGI,
        FACING_CREATE_CHATROOM_PATH,
        true,
        Some(1),
        move |_, _| {
            let mut out = vec![
                p::uint(2, u64::from(op_code)),
                p::bytes(3, pw.as_bytes()),
                float(4, longitude),
                float(5, latitude),
                p::int32(6, prec),
                p::int32(9, 1),
            ];
            if !tkt.is_empty() {
                out.push(p::bytes(10, tkt.as_bytes()));
            }
            Ok(out)
        },
        before_submit,
    )
    .await?;
    decode_facing_chatroom_resp(&f)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RadarMemberSummary {
    pub username: String,
    pub distance: u32,
    pub nickname: String,
    pub small_img_url: String,
    pub encode_username: String,
    pub antispam_ticket: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RadarSearchReply {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ticket: Option<String>,
    pub op_code: u32,
    #[serde(default)]
    pub members: Vec<RadarMemberSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

pub fn decode_radar_search_resp(fields: &[p::Field]) -> Result<RadarSearchReply> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    let ticket = opt_str(fields, 2)?;
    let op_code = opt_u32(fields, 3)?.unwrap_or(0);
    let mut members = Vec::new();
    for mb in repeated_bytes(fields, 5) {
        if let Ok(mf) = p::decode(mb) {
            let username = opt_str(&mf, 1)?.unwrap_or_default();
            let encode_username = opt_str(&mf, 5)?.unwrap_or_default();
            if !username.is_empty() || !encode_username.is_empty() {
                members.push(RadarMemberSummary {
                    username,
                    distance: opt_u32(&mf, 2)?.unwrap_or(0),
                    nickname: opt_str(&mf, 3)?.unwrap_or_default(),
                    small_img_url: opt_str(&mf, 4)?.unwrap_or_default(),
                    encode_username,
                    antispam_ticket: opt_str(&mf, 6)?.unwrap_or_default(),
                });
            }
        }
    }
    Ok(RadarSearchReply { ok: true, ticket, op_code, members, detail: None })
}

pub async fn radar_search_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op_code: u32,
    longitude: f32,
    latitude: f32,
    precision: Option<i32>,
    before_submit: F,
) -> Result<RadarSearchReply> {
    let prec = precision.unwrap_or(50);
    let f = call_cat1_cgi(
        rpc,
        RADAR_SEARCH_CGI,
        RADAR_SEARCH_PATH,
        true,
        Some(1),
        move |_, _| {
            Ok(vec![
                p::uint(2, u64::from(op_code)),
                float(3, longitude),
                float(4, latitude),
                p::int32(5, prec),
                p::int32(8, 1),
            ])
        },
        before_submit,
    )
    .await?;
    decode_radar_search_resp(&f)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MobileFriendSummary {
    pub username: String,
    pub nickname: String,
    pub mobile_md5: String,
    pub alias: String,
    pub signature: String,
    pub big_head_img_url: String,
    pub small_head_img_url: String,
    pub antispam_ticket: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MobileContactsReply {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub md5: Option<String>,
    #[serde(default)]
    pub friends: Vec<MobileFriendSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

fn normalize_mobile_entries(inputs: &[String]) -> Vec<String> {
    inputs
        .iter()
        .filter_map(|raw| {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return None;
            }
            if trimmed.len() == 32 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Some(trimmed.to_ascii_lowercase());
            }
            let digits: String = trimmed.chars().filter(|c| c.is_ascii_digit()).collect();
            let stripped = digits.strip_prefix("86").filter(|s| s.len() == 11).unwrap_or(&digits);
            if stripped.len() < 7 {
                return None;
            }
            Some(hex::encode(wechat_protocol::crypto::md5(stripped.as_bytes())))
        })
        .take(500)
        .collect()
}

pub fn decode_get_mfriend_resp(fields: &[p::Field]) -> Result<MobileContactsReply> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    let md5 = opt_str(fields, 4)?;
    let mut friends = Vec::new();
    for mb in repeated_bytes(fields, 3) {
        if let Ok(mf) = p::decode(mb) {
            let username = opt_str(&mf, 1)?.unwrap_or_default();
            if username.is_empty() {
                continue;
            }
            friends.push(MobileFriendSummary {
                username,
                nickname: opt_str(&mf, 2)?.unwrap_or_default(),
                mobile_md5: opt_str(&mf, 3)?.unwrap_or_default(),
                signature: opt_str(&mf, 7)?.unwrap_or_default(),
                alias: opt_str(&mf, 9)?.unwrap_or_default(),
                big_head_img_url: opt_str(&mf, 18)?.unwrap_or_default(),
                small_head_img_url: opt_str(&mf, 19)?.unwrap_or_default(),
                antispam_ticket: opt_str(&mf, 20)?.unwrap_or_default(),
            });
        }
    }
    Ok(MobileContactsReply { ok: true, md5, friends, detail: None })
}

pub async fn mobile_contacts_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    action: &str,
    mobiles: &[String],
    md5: Option<&str>,
    before_submit: F,
) -> Result<MobileContactsReply> {
    let normalized = normalize_mobile_entries(mobiles);
    match action.trim() {
        "upload" => {
            ensure!(!normalized.is_empty(), "empty_mobile_contacts");
            let items = normalized.clone();
            let _ = call_cat1_cgi(
                rpc,
                UPLOAD_MCONTACT_CGI,
                UPLOAD_MCONTACT_PATH,
                true,
                Some(1),
                move |state, _| {
                    let mut out = vec![
                        p::bytes(2, state.own_username.as_bytes()),
                        p::int32(3, 1),
                        p::bytes(4, b""),
                        p::int32(5, items.len() as i32),
                    ];
                    for m in &items {
                        let mm = p::message(&[p::bytes(1, m.as_bytes())])?;
                        out.push(p::bytes(6, &mm));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            Ok(MobileContactsReply {
                ok: true,
                md5: None,
                friends: Vec::new(),
                detail: Some(format!("uploaded_{}", normalized.len())),
            })
        }
        "match" => {
            if !normalized.is_empty() {
                let upload_items = normalized.clone();
                let _ = call_cat1_cgi(
                    rpc,
                    UPLOAD_MCONTACT_CGI,
                    UPLOAD_MCONTACT_PATH,
                    true,
                    Some(1),
                    move |state, _| {
                        let mut out = vec![
                            p::bytes(2, state.own_username.as_bytes()),
                            p::int32(3, 1),
                            p::bytes(4, b""),
                            p::int32(5, upload_items.len() as i32),
                        ];
                        for m in &upload_items {
                            let mm = p::message(&[p::bytes(1, m.as_bytes())])?;
                            out.push(p::bytes(6, &mm));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await;
            }
            let md5_s = md5.map(str::trim).unwrap_or("").to_owned();
            let match_items = normalized.clone();
            let f = call_cat1_cgi(
                rpc,
                GET_MFRIEND_CGI,
                GET_MFRIEND_PATH,
                true,
                Some(1),
                move |_, _| {
                    let mut out = vec![p::uint(2, 0)];
                    if !md5_s.is_empty() {
                        out.push(p::bytes(3, md5_s.as_bytes()));
                    }
                    out.push(p::int32(4, match_items.len() as i32));
                    for m in &match_items {
                        let mm = p::message(&[p::bytes(1, m.as_bytes())])?;
                        out.push(p::bytes(5, &mm));
                    }
                    out.push(p::uint(8, 1));
                    Ok(out)
                },
                &before_submit,
            )
            .await?;
            let mut reply = decode_get_mfriend_resp(&f)?;
            if reply.friends.is_empty() && !normalized.is_empty() {
                let list_items = normalized.clone();
                if let Ok(lf) = call_cat1_cgi(
                    rpc,
                    LIST_MFRIEND_CGI,
                    LIST_MFRIEND_PATH,
                    true,
                    Some(1),
                    move |_, _| {
                        let mut out = vec![p::uint(3, list_items.len() as u64)];
                        for m in &list_items {
                            let mm = p::message(&[p::bytes(1, m.as_bytes())])?;
                            out.push(p::bytes(4, &mm));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await
                {
                    for mb in repeated_bytes(&lf, 4) {
                        if let Ok(mf) = p::decode(mb) {
                            let username = opt_str(&mf, 1)?.unwrap_or_default();
                            if !username.is_empty() {
                                reply.friends.push(MobileFriendSummary {
                                    username,
                                    nickname: opt_str(&mf, 2)?.unwrap_or_default(),
                                    mobile_md5: opt_str(&mf, 3)?.unwrap_or_default(),
                                    small_head_img_url: opt_str(&mf, 4)?.unwrap_or_default(),
                                    ..Default::default()
                                });
                            }
                        }
                    }
                }
            }
            Ok(reply)
        }
        _ => anyhow::bail!("unsupported_mobile_contacts_op"),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FavSpaceInfoReply {
    pub ok: bool,
    pub used_size: u64,
    pub total_size: u64,
    pub max_file_size: u32,
    pub max_auto_upload_size: u32,
    pub max_auto_download_size: u32,
}

pub fn decode_fav_space_info_resp(fields: &[p::Field]) -> Result<FavSpaceInfoReply> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    Ok(FavSpaceInfoReply {
        ok: true,
        used_size: opt_u64(fields, 2)?.unwrap_or(0),
        total_size: opt_u64(fields, 3)?.unwrap_or(0),
        max_file_size: opt_u32(fields, 4)?.unwrap_or(0),
        max_auto_upload_size: opt_u32(fields, 5)?.unwrap_or(0),
        max_auto_download_size: opt_u32(fields, 6)?.unwrap_or(0),
    })
}

pub async fn fav_space_info_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    before_submit: F,
) -> Result<FavSpaceInfoReply> {
    let f = call_cat1_cgi(
        rpc,
        GET_FAV_INFO_CGI,
        GET_FAV_INFO_PATH,
        true,
        Some(1),
        |_, _| Ok(vec![]),
        before_submit,
    )
    .await?;
    decode_fav_space_info_resp(&f)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SubscribeMsgItemSummary {
    pub template_id: String,
    pub title: String,
    pub setting_status: u32,
    pub is_open: bool,
    pub is_ban: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SubscribeMsgReply {
    pub ok: bool,
    pub is_open: bool,
    pub notify_switch_status: u32,
    #[serde(default)]
    pub items: Vec<SubscribeMsgItemSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

pub fn decode_subscribe_msg_resp(fields: &[p::Field]) -> Result<SubscribeMsgReply> {
    check_base_response(ExtensionService::Ecosystem, fields)?;
    let is_open = opt_u32(fields, 9)?.unwrap_or(1) != 0;
    let notify_switch_status = opt_u32(fields, 22)?.unwrap_or(if is_open { 1 } else { 0 });
    let mut items = Vec::new();
    for ib in repeated_bytes(fields, 2) {
        if let Ok(it) = p::decode(ib) {
            let template_id = opt_str(&it, 1)?.unwrap_or_default();
            let title = opt_str(&it, 4)?.unwrap_or_default();
            if !template_id.is_empty() || !title.is_empty() {
                items.push(SubscribeMsgItemSummary {
                    template_id,
                    title,
                    setting_status: opt_u32(&it, 6)?.unwrap_or(0),
                    is_open: opt_u32(&it, 8)?.unwrap_or(0) != 0,
                    is_ban: opt_u32(&it, 9)?.unwrap_or(0) != 0,
                });
            }
        }
    }
    Ok(SubscribeMsgReply { ok: true, is_open, notify_switch_status, items, detail: None })
}

pub async fn subscribe_msg_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    action: &str,
    biz_username: &str,
    is_open: Option<bool>,
    before_submit: F,
) -> Result<SubscribeMsgReply> {
    let uname = biz_username.trim().to_owned();
    ensure!(!uname.is_empty() && uname.len() <= 128, "invalid_biz_username");
    match action.trim() {
        "get" => {
            let u = uname.clone();
            let f = call_cat1_cgi(
                rpc,
                SUBSCRIBE_MSG_CGI,
                SUBSCRIBE_MSG_PATH,
                true,
                Some(1),
                move |_, _| Ok(vec![p::bytes(2, u.as_bytes()), p::uint(3, 1)]),
                before_submit,
            )
            .await?;
            decode_subscribe_msg_resp(&f)
        }
        "set" => {
            let open = is_open.unwrap_or(true);
            let u = uname.clone();
            let f = call_cat1_cgi(
                rpc,
                SUBSCRIBE_MSG_CGI,
                SUBSCRIBE_MSG_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, u.as_bytes()),
                        p::uint(3, 2),
                        p::uint(7, if open { 1 } else { 0 }),
                        p::uint(16, if open { 1 } else { 2 }),
                    ])
                },
                before_submit,
            )
            .await?;
            let mut reply = decode_subscribe_msg_resp(&f)?;
            reply.is_open = open;
            Ok(reply)
        }
        _ => anyhow::bail!("unsupported_subscribe_msg_op"),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct InvoiceTitleItem {
    #[serde(default)]
    pub id: u32,
    #[serde(default)]
    pub title_type: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub tax_number: String,
    #[serde(default)]
    pub company_address: String,
    #[serde(default)]
    pub telephone: String,
    #[serde(default)]
    pub bank_name: String,
    #[serde(default)]
    pub bank_account: String,
    #[serde(default)]
    pub email: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct InvoiceTitleReply {
    pub ok: bool,
    #[serde(default)]
    pub items: Vec<InvoiceTitleItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raw_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

fn parse_kv_invoice_group(
    group_obj: &serde_json::Value,
    list: &[serde_json::Value],
) -> Option<InvoiceTitleItem> {
    let mut flat = serde_json::Map::new();
    if let Some(gid) = group_obj.get("group_id").or_else(|| group_obj.get("id")) {
        flat.insert("group_id".into(), gid.clone());
    }
    for entry in list {
        let Some(raw_key) = entry.get("key").and_then(|v| v.as_str()).map(str::trim) else {
            continue;
        };
        let key = raw_key.strip_prefix("invoice_info.").unwrap_or(raw_key);
        let Some(val) = entry.get("value").and_then(|v| v.as_str()).map(str::trim) else {
            continue;
        };
        if !key.is_empty() {
            flat.insert(key.to_owned(), serde_json::Value::String(val.to_owned()));
        }
    }
    parse_one_invoice_obj(&serde_json::Value::Object(flat)).ok()
}

fn parse_invoice_items_from_json(raw: &str) -> Vec<InvoiceTitleItem> {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(raw) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    if let Some(arr) = val.get("invoice_info").and_then(|v| v.as_array()) {
        for obj in arr {
            if let Ok(item) = parse_one_invoice_obj(obj) {
                out.push(item);
            }
        }
    }
    if out.is_empty() {
        if let Some(groups) = val.get("user_info_list").and_then(|v| v.as_array()) {
            for g in groups {
                let gkey = g.get("group_key").and_then(|v| v.as_str()).unwrap_or("");
                if !gkey.is_empty() && gkey != "invoice_info" {
                    continue;
                }
                if let Some(list) = g.get("group_info_list").and_then(|v| v.as_array()) {
                    if list.iter().any(|x| x.get("key").is_some() && x.get("value").is_some()) {
                        if let Some(item) = parse_kv_invoice_group(g, list) {
                            out.push(item);
                        }
                    } else {
                        for item_obj in list {
                            if let Ok(item) = parse_one_invoice_obj(item_obj) {
                                out.push(item);
                            }
                        }
                    }
                }
            }
        }
    }
    out
}

fn parse_one_invoice_obj(v: &serde_json::Value) -> Result<InvoiceTitleItem> {
    let str_key = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").trim().to_owned();
    let title = str_key("title");
    ensure!(!title.is_empty(), "empty_invoice_title");
    let id = v.get("group_id").or_else(|| v.get("id")).and_then(|x| x.as_u64()).unwrap_or(0) as u32;
    let ttype = v
        .get("type")
        .or_else(|| v.get("title_type"))
        .and_then(|x| x.as_str().map(str::to_owned).or_else(|| x.as_u64().map(|n| n.to_string())))
        .unwrap_or_else(|| "0".to_owned());
    Ok(InvoiceTitleItem {
        id,
        title_type: ttype,
        title,
        tax_number: str_key("taxNumber").if_empty_then(|| str_key("tax_number")),
        company_address: str_key("companyAddress").if_empty_then(|| str_key("company_address")),
        telephone: str_key("telephone"),
        bank_name: str_key("bankName").if_empty_then(|| str_key("bank_name")),
        bank_account: str_key("bankAccount").if_empty_then(|| str_key("bank_account")),
        email: str_key("email"),
    })
}

trait StrIfEmpty {
    fn if_empty_then(self, f: impl FnOnce() -> String) -> String;
}
impl StrIfEmpty for String {
    fn if_empty_then(self, f: impl FnOnce() -> String) -> String {
        if self.is_empty() { f() } else { self }
    }
}

pub async fn invoice_title_action_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    action: &str,
    item: Option<&InvoiceTitleItem>,
    group_id: Option<u32>,
    before_submit: F,
) -> Result<InvoiceTitleReply> {
    const INVOICE_KEYS: [&str; 9] = [
        "invoice_info.title",
        "invoice_info.tax_number",
        "invoice_info.company_address",
        "invoice_info.telephone",
        "invoice_info.bank_name",
        "invoice_info.bank_account",
        "invoice_info.phone",
        "invoice_info.email",
        "invoice_info.type",
    ];
    match action.trim() {
        "list" => {
            let primary = call_cat1_cgi(
                rpc,
                AUTOFILL_GET_CGI,
                AUTOFILL_GET_PATH,
                true,
                Some(1),
                |_, _| {
                    let mut fields = vec![p::bytes(2, b""), boolean(3, false)];
                    for key in INVOICE_KEYS {
                        fields.push(p::bytes(4, key.as_bytes()));
                    }
                    fields.push(p::uint(5, 2));
                    fields.push(p::uint(6, 1));
                    Ok(fields)
                },
                &before_submit,
            )
            .await;
            let f = match primary {
                Ok(ok) => ok,
                Err(_) => {
                    call_cat1_cgi(
                        rpc,
                        AUTOFILL_GET_CGI,
                        AUTOFILL_GET_PATH,
                        true,
                        Some(1),
                        |_, _| {
                            Ok(vec![
                                p::bytes(2, b""),
                                boolean(3, true),
                                p::uint(5, 2),
                                p::uint(6, 1),
                            ])
                        },
                        &before_submit,
                    )
                    .await?
                }
            };
            let raw_json = opt_str(&f, 2)?;
            let items = raw_json.as_deref().map(parse_invoice_items_from_json).unwrap_or_default();
            Ok(InvoiceTitleReply { ok: true, items, raw_json, detail: None })
        }
        "save" => {
            let it = item.ok_or_else(|| anyhow::anyhow!("missing_invoice_item"))?;
            ensure!(!it.title.trim().is_empty() && it.title.len() <= 200, "invalid_invoice_title");
            let structured_payload = serde_json::json!({
                "user_info_list": [{
                    "group_key": "invoice_info",
                    "group_id": it.id,
                    "group_info_list": [
                        { "key": "type", "value": it.title_type },
                        { "key": "title", "value": it.title.trim() },
                        { "key": "tax_number", "value": it.tax_number.trim() },
                        { "key": "company_address", "value": it.company_address.trim() },
                        { "key": "telephone", "value": it.telephone.trim() },
                        { "key": "bank_name", "value": it.bank_name.trim() },
                        { "key": "bank_account", "value": it.bank_account.trim() },
                        { "key": "email", "value": it.email.trim() },
                    ],
                }]
            })
            .to_string();
            let primary = call_cat1_cgi(
                rpc,
                AUTOFILL_SAVE_CGI,
                AUTOFILL_SAVE_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, b""),
                        p::bytes(3, structured_payload.as_bytes()),
                        p::uint(4, 2),
                        p::uint(5, 1),
                    ])
                },
                &before_submit,
            )
            .await;
            if primary.is_err() {
                let flat_payload = serde_json::json!({
                    "group_key": "invoice_info",
                    "group_id": it.id,
                    "type": it.title_type,
                    "title": it.title.trim(),
                    "taxNumber": it.tax_number.trim(),
                    "companyAddress": it.company_address.trim(),
                    "telephone": it.telephone.trim(),
                    "bankName": it.bank_name.trim(),
                    "bankAccount": it.bank_account.trim(),
                    "email": it.email.trim(),
                })
                .to_string();
                let _ = call_cat1_cgi(
                    rpc,
                    AUTOFILL_SAVE_CGI,
                    AUTOFILL_SAVE_PATH,
                    true,
                    Some(1),
                    move |_, _| {
                        Ok(vec![
                            p::bytes(2, b""),
                            p::bytes(3, flat_payload.as_bytes()),
                            p::uint(4, 2),
                            p::uint(5, 1),
                        ])
                    },
                    &before_submit,
                )
                .await?;
            }
            Ok(InvoiceTitleReply { ok: true, items: vec![it.clone()], raw_json: None, detail: Some("saved".into()) })
        }
        "delete" => {
            let gid = group_id.or(item.map(|i| i.id)).ok_or_else(|| anyhow::anyhow!("missing_invoice_id"))?;
            let _ = call_cat1_cgi(
                rpc,
                AUTOFILL_DELETE_CGI,
                AUTOFILL_DELETE_PATH,
                true,
                Some(1),
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, b""),
                        p::bytes(3, b"invoice_info"),
                        p::uint(4, u64::from(gid)),
                        p::uint(5, 2),
                        p::uint(7, 1),
                    ])
                },
                before_submit,
            )
            .await?;
            Ok(InvoiceTitleReply { ok: true, items: Vec::new(), raw_json: None, detail: Some("deleted".into()) })
        }
        _ => anyhow::bail!("unsupported_invoice_action"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cat1_decoders_and_constants_verified() {
        assert_eq!(FINDER_STREAM_CGI, 3901);
        assert_eq!(TEXT_STATUS_LIKE_CGI, 4099);
        assert_eq!(RECOMMEND_PANEL_EMOJI_CGI, 3793);
        assert_eq!(GET_RECOMMEND_RINGBACK_CGI, 4215);
        assert_eq!(ROOM_TOOLS_ALTER_TODO_CGI, 3618);
        assert_eq!(WERUN_HISTORY_CGI, 4835);
        assert_eq!(RCPT_QUERY_CGI, 417);
        assert_eq!(KEYBOARD_SUG_CGI, 4591);
        assert_eq!(MY_REDPACKET_COVER_CGI, 8946);

        // Finder stream decode
        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let media = p::message(&[
            p::bytes(1, b"https://cdn.example/v.mp4"),
            p::bytes(11, b"https://cdn.example/cover.jpg"),
        ])
        .unwrap();
        let desc = p::message(&[p::bytes(1, b"Test Video"), p::bytes(2, &media)]).unwrap();
        let obj = p::message(&[
            p::uint(1, 999),
            p::bytes(2, b"AuthorX"),
            p::bytes(3, b"v2_060000"),
            p::bytes(4, &desc),
            p::uint(6, 1),
            p::uint(14, 88),
            p::uint(15, 12),
            p::bytes(25, b"nonce_1"),
        ])
        .unwrap();
        let stream_raw = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &obj), p::uint(24, 1)]).unwrap();
        let stream = decode_finder_stream_resp(&stream_raw, 2, 3, 24).unwrap();
        assert_eq!(stream.feeds.len(), 1);
        assert_eq!(stream.feeds[0].object_id, "999");
        assert!(stream.feeds[0].liked_by_me);
        assert!(stream.has_more);

        // RingBack detail decode: MusicRingBackDetail tag 1 = MusicRingBack (1=sid)
        let mr = p::message(&[p::uint(1, 42)]).unwrap();
        let mdetail = p::message(&[
            p::bytes(1, &mr),
            p::bytes(2, "稻香".as_bytes()),
            p::bytes(3, "周杰伦".as_bytes()),
            p::bytes(5, b"https://cdn.example/ring.mp3"),
            p::uint(6, 30000),
            p::uint(9, 1234),
        ])
        .unwrap();
        let rdetail = p::message(&[p::uint(1, 1), p::bytes(2, &mdetail)]).unwrap();
        let item = decode_ringback_detail(&rdetail, None).unwrap();
        assert_eq!(item.ring_id, "42");
        assert_eq!(item.title, "稻香");
        assert_eq!(item.setting_count, 1234);

        // RcptInfoQueryResponse has baseResponse at tag 3 and rcptinfolist at tag 1
        let rnode = encode_rcpt_node(&RcptAddressNode {
            id: 7,
            name: "张三".into(),
            phone: "13800138000".into(),
            province: "广东省".into(),
            city: "深圳市".into(),
            district: "南山区".into(),
            detail: "科技园".into(),
            zipcode: "518000".into(),
        })
        .unwrap();
        let rlist = p::message(&[p::uint(1, 1), p::bytes(2, &rnode)]).unwrap();
        let rquery = p::message(&[p::bytes(1, &rlist), p::bytes(3, &base_ok)]).unwrap();
        let rf = p::decode(&rquery).unwrap();
        check_base_response_at(&rf, 3).unwrap();
        let nodes = decode_rcpt_list(&rf, 1);
        assert_eq!(nodes.len(), 1);
        assert_eq!(nodes[0].name, "张三");
        assert_eq!(nodes[0].id, 7);
    }

    #[test]
    fn rcpt_node_uses_sk_builtin_strings_and_roundtrips() {
        let node = RcptAddressNode {
            id: 3,
            name: "张三".into(),
            phone: "13800000000".into(),
            province: "贵州".into(),
            city: "贵阳".into(),
            district: "开阳县".into(),
            detail: "某路1号".into(),
            zipcode: "550300".into(),
        };
        let raw = encode_rcpt_node(&node).unwrap();
        let f = p::decode(&raw).unwrap();
        // tag 8 (name) must be an SKBuiltinString_t message, not raw utf-8.
        let name_msg = p::decode(opt_bytes(&f, 8).unwrap().unwrap()).unwrap();
        assert_eq!(opt_str(&name_msg, 1).unwrap().as_deref(), Some("张三"));
        assert_eq!(decode_rcpt_node(&raw).unwrap(), node);

        // DailySportRecord nested protobufs: rankDesc(2), SportRecord(3), likeUserDetail(5), isLike(6), SportGoal(7)
        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let rank_desc = p::message(&[p::bytes(1, "第2名".as_bytes()), p::uint(2, 856)]).unwrap();
        let sport_km = p::message(&[p::bytes(4, "跑步".as_bytes()), p::uint(5, 2)]).unwrap();
        let sport_steps = p::message(&[p::bytes(4, "步数".as_bytes()), p::uint(5, 856)]).unwrap();
        let like_user = p::message(&[p::uint(1, 1734220900), p::bytes(2, b"wxid_alice")]).unwrap();
        let goal = p::message(&[p::bytes(4, b"10000")]).unwrap();
        let day_msg = p::message(&[
            p::uint(1, 1734220800),
            p::bytes(2, &rank_desc),
            p::bytes(3, &sport_km),
            p::bytes(3, &sport_steps),
            p::uint(4, 3),
            p::bytes(5, &like_user),
            p::uint(6, 1),
            p::bytes(7, &goal),
        ])
        .unwrap();
        let hist_raw = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &day_msg)]).unwrap();
        let hist = decode_werun_history_resp(&hist_raw).unwrap();
        assert_eq!(hist.len(), 1);
        assert_eq!(hist[0].steps, 856);
        assert_eq!(hist[0].rank_desc, "第2名");
        assert_eq!(hist[0].like_count, 3);
        assert!(hist[0].is_like);
        assert_eq!(hist[0].sport_goal, 10000);
        assert_eq!(hist[0].like_list.len(), 1);
        assert_eq!(hist[0].like_list[0].username, "wxid_alice");
    }

    #[test]
    fn contact_privacy_bits_decode() {
        let s = ContactPrivacyState::from_bits("wxid_a", 0x800000 | 0x10000 | 0x8, 0xFFFF_FFFF);
        assert!(s.chats_only && s.hide_their_posts && !s.hide_my_posts && s.blocked);
    }

    #[test]
    fn privacy_function_switches_match_wechat_8081() {
        // need_verify_friend: direct polarity (status & 0x20: 1 = require verify)
        assert_eq!(resolve_privacy_function_switches("need_verify_friend", true, 0), Some(vec![(4, 1)]));
        assert_eq!(resolve_privacy_function_switches("need_verify_friend", false, 0), Some(vec![(4, 2)]));
        // Add-me ways: inverted polarity (bit == 0 means allow -> switch_value = 2)
        assert_eq!(resolve_privacy_function_switches("find_by_wechat_id", true, 0), Some(vec![(25, 2)]));
        assert_eq!(resolve_privacy_function_switches("find_by_wechat_id", false, 0), Some(vec![(25, 1)]));
        assert_eq!(resolve_privacy_function_switches("find_by_phone", true, 0), Some(vec![(8, 2)]));
        assert_eq!(resolve_privacy_function_switches("find_by_phone", false, 0), Some(vec![(8, 1)]));
        assert_eq!(resolve_privacy_function_switches("find_by_qq", true, 0), Some(vec![(2, 2), (3, 2)]));
        assert_eq!(resolve_privacy_function_switches("find_by_qq", false, 0), Some(vec![(2, 1), (3, 1)]));
        assert_eq!(resolve_privacy_function_switches("add_by_group", true, 0), Some(vec![(38, 2)]));
        assert_eq!(resolve_privacy_function_switches("add_by_qrcode", true, 0), Some(vec![(39, 2)]));
        assert_eq!(resolve_privacy_function_switches("add_by_card", true, 0), Some(vec![(40, 2)]));
        assert_eq!(resolve_privacy_function_switches("add_by_other", true, 0), Some(vec![(105, 2)]));
        assert_eq!(resolve_privacy_function_switches("recommend_phone_contacts", true, 0), Some(vec![(7, 2)]));
        assert_eq!(resolve_privacy_function_switches("recommend_phone_contacts", false, 0), Some(vec![(7, 1)]));
        // Discover entrances (direct polarity: 1=show, 2=hide)
        assert_eq!(resolve_privacy_function_switches("discover_scan", true, 0), Some(vec![(43, 1)]));
        assert_eq!(resolve_privacy_function_switches("discover_scan", false, 0), Some(vec![(43, 2)]));
        assert_eq!(resolve_privacy_function_switches("discover_search", true, 0), Some(vec![(44, 1)]));
        assert_eq!(resolve_privacy_function_switches("discover_appbrand", true, 0), Some(vec![(47, 1)]));
        assert_eq!(resolve_privacy_function_switches("discover_wesee", false, 0), Some(vec![(49, 2)]));
        assert_eq!(resolve_privacy_function_switches("discover_finder", true, 0), Some(vec![(50, 1)]));
        assert_eq!(resolve_privacy_function_switches("discover_finder_live", false, 0), Some(vec![(55, 2)]));
    }

    #[test]
    fn ringback_protocol_decoders_and_encoders_match_8081() {
        assert_eq!(DELETE_HISTORY_RINGBACK_CGI, 9240);
        assert_eq!(CLEAR_ALL_HISTORY_RINGBACK_CGI, 11190);
        assert_eq!(GET_RINGBACK_DETAIL_CGI, 6296);

        // MusicRingBackDetail: repeated singers (tag 3) and seconds->ms duration (tag 6 < 1000)
        let mr = p::message(&[p::uint(1, 77)]).unwrap();
        let mdetail = p::message(&[
            p::bytes(1, &mr),
            p::bytes(2, "晴天".as_bytes()),
            p::bytes(3, "周杰伦".as_bytes()),
            p::bytes(3, "嘉宾".as_bytes()),
            p::bytes(5, b"https://cdn.example/qingtian.mp3"),
            p::uint(6, 32),
            p::uint(9, 888),
        ])
        .unwrap();
        let m_rdetail = p::message(&[p::uint(1, 1), p::bytes(2, &mdetail)]).unwrap();

        // FinderRingBackDetail: objectId + nonceId + newBgminfo
        let fr = p::message(&[p::uint(1, 9876543210), p::bytes(2, b"nonce_rb")]).unwrap();
        let new_bgm = p::message(&[p::bytes(1, "BGM歌名".as_bytes()), p::bytes(2, "BGM歌手".as_bytes())]).unwrap();
        let fdetail = p::message(&[
            p::bytes(1, &fr),
            p::bytes(3, b"https://cdn.example/fthumb.jpg"),
            p::bytes(4, "视频号作者".as_bytes()),
            p::bytes(8, b"v2_author@finder"),
            p::uint(9, 55),
            p::bytes(14, "视频原标题".as_bytes()),
            p::bytes(17, &new_bgm),
        ])
        .unwrap();
        let f_rdetail = p::message(&[p::uint(1, 2), p::bytes(3, &fdetail)]).unwrap();

        // GetRecommendRingBackResponse: info tag 1=offset, tag 2=ringBackDetail
        let rec_info = p::message(&[p::uint(1, 20), p::bytes(2, &m_rdetail)]).unwrap();
        let rec_resp = p::decode(&p::message(&[p::uint(2, 1), p::bytes(3, &rec_info)]).unwrap()).unwrap();
        let rec_reply = decode_recommend_ringback_resp(&rec_resp, 0);
        assert!(rec_reply.has_more);
        assert_eq!(rec_reply.next_offset, 20);
        assert_eq!(rec_reply.items.len(), 1);
        assert_eq!(rec_reply.items[0].author, "周杰伦 / 嘉宾");
        assert_eq!(rec_reply.items[0].duration_ms, 32000);

        // GetAllFriendRingBackResponse: info tag 1=userName, tag 2=ringBack, tag 3=ringBackDetail, tag 4=seq
        let rb_outer = p::message(&[p::uint(1, 2), p::uint(2, 5), p::uint(3, 35)]).unwrap();
        let fr_info = p::message(&[
            p::bytes(1, b"wxid_friend1"),
            p::bytes(2, &rb_outer),
            p::bytes(3, &f_rdetail),
            p::uint(4, 12345),
        ])
        .unwrap();
        let fr_resp = p::decode(&p::message(&[p::uint(2, 1), p::bytes(3, &fr_info)]).unwrap()).unwrap();
        let fr_reply = decode_all_friend_ringback_resp(&fr_resp).unwrap();
        assert!(fr_reply.has_more);
        assert_eq!(fr_reply.next_seq, 12345);
        assert_eq!(fr_reply.items.len(), 1);
        assert_eq!(fr_reply.items[0].ring_id, "9876543210");
        assert_eq!(fr_reply.items[0].finder_nonce_id.as_deref(), Some("nonce_rb"));
        assert_eq!(fr_reply.items[0].friend_username.as_deref(), Some("wxid_friend1"));
        assert_eq!(fr_reply.items[0].start_ts, 5);
        assert_eq!(fr_reply.items[0].end_ts, 35);

        // GetHistoryRingBackResponse: info tag 1=ringBackDetail, tag 2=updateTime, tag 3=seq
        let hist_info = p::message(&[p::bytes(1, &m_rdetail), p::uint(2, 1734300000), p::uint(3, 99)]).unwrap();
        let hist_resp = p::decode(&p::message(&[p::uint(2, 0), p::bytes(3, &hist_info)]).unwrap()).unwrap();
        let hist_reply = decode_history_ringback_resp(&hist_resp);
        assert!(!hist_reply.has_more);
        assert_eq!(hist_reply.next_seq, 99);
        assert_eq!(hist_reply.items[0].update_time, 1734300000);
        assert_eq!(hist_reply.items[0].ring_id, "77");

        // encode_ringback_pb & encode_simple_ringback_pb wire tags
        let encoded_rb = encode_ringback_pb(2, "9876543210", Some("nonce_rb"), 3, 28).unwrap();
        let rb_fields = p::decode(&encoded_rb).unwrap();
        assert_eq!(opt_u32(&rb_fields, 1).unwrap(), Some(2));
        assert_eq!(opt_u32(&rb_fields, 2).unwrap(), Some(3));
        assert_eq!(opt_u32(&rb_fields, 3).unwrap(), Some(28));
        let fb = p::decode(opt_bytes(&rb_fields, 5).unwrap().unwrap()).unwrap();
        assert_eq!(opt_u64(&fb, 1).unwrap(), Some(9876543210));
        assert_eq!(opt_str(&fb, 2).unwrap().as_deref(), Some("nonce_rb"));

        let simple = encode_simple_ringback_pb(1, "77", None).unwrap();
        let sf = p::decode(&simple).unwrap();
        assert_eq!(opt_u32(&sf, 1).unwrap(), Some(1));
        let mb = p::decode(opt_bytes(&sf, 2).unwrap().unwrap()).unwrap();
        assert_eq!(opt_u32(&mb, 1).unwrap(), Some(77));

        // GetFriendRingBackResponse: tag 2 = friendRingBackInfo (exclusive), tag 3 = globalRingBackInfo
        let rb_ex = p::message(&[p::uint(1, 1), p::uint(2, 10), p::uint(3, 40)]).unwrap();
        let ex_info = p::message(&[p::bytes(1, &rb_ex), p::bytes(2, &f_rdetail)]).unwrap();
        let rb_gl = p::message(&[p::uint(1, 1), p::uint(2, 2), p::uint(3, 25)]).unwrap();
        let gl_info = p::message(&[p::bytes(1, &rb_gl), p::bytes(2, &m_rdetail)]).unwrap();
        let gfr_resp = p::decode(&p::message(&[p::bytes(2, &ex_info), p::bytes(3, &gl_info)]).unwrap()).unwrap();
        let gfr_reply = decode_friend_ringback_resp(&gfr_resp, "wxid_peer_99");
        assert_eq!(gfr_reply.items.len(), 2);
        assert!(gfr_reply.items[0].is_exclusive);
        assert_eq!(gfr_reply.items[0].friend_username.as_deref(), Some("wxid_peer_99"));
        assert_eq!(gfr_reply.items[0].start_ts, 10);
        assert_eq!(gfr_reply.items[0].end_ts, 40);
        assert!(!gfr_reply.items[1].is_exclusive);
        assert_eq!(gfr_reply.items[1].friend_username, None);
        assert_eq!(gfr_reply.items[1].ring_id, "77");

        // isInvalid = 1 items are filtered out
        let inv_detail = p::message(&[p::uint(1, 1), p::bytes(2, &mdetail), p::uint(5, 1)]).unwrap();
        let inv_info = p::message(&[p::bytes(1, &rb_ex), p::bytes(2, &inv_detail)]).unwrap();
        let inv_resp = p::decode(&p::message(&[p::bytes(2, &inv_info), p::bytes(3, &gl_info)]).unwrap()).unwrap();
        let inv_reply = decode_friend_ringback_resp(&inv_resp, "wxid_peer_99");
        assert_eq!(inv_reply.items.len(), 1);
        assert!(!inv_reply.items[0].is_exclusive);
    }

    #[test]
    fn emoji_store_pagination_redpacket_cover_and_batch_mod_type_verified() {
        // 1. GetEmotionListResponse pagination cursor (reqBuf = SKBuiltinBuffer_t at tag 2, ret=2)
        let base_ret2 = p::message(&[p::int32(1, 2)]).unwrap();
        let pack = p::message(&[
            p::bytes(1, b"com.tencent.xin.emoticon.test"),
            p::bytes(3, "测试专辑".as_bytes()),
        ])
        .unwrap();
        let raw_list = p::message(&[
            p::bytes(1, &base_ret2),
            p::bytes(2, &p::buffer(b"cursor_abc")),
            p::bytes(4, &pack),
        ])
        .unwrap();
        let list_reply = decode_emotion_list_reply(&p::decode(&raw_list).unwrap()).unwrap();
        assert!(list_reply.has_more);
        assert_eq!(list_reply.next_cursor_base64, Some(STANDARD.encode(b"cursor_abc")));
        assert_eq!(list_reply.packs.len(), 1);

        // 2. RecommendPanelEmojiRequest + RecommendPanelEmojiResponse exact WeChat 8.0.81 wire tags
        let raw_rec_req = encode_recommend_panel_emoji_request(
            "开心",
            "wxid_friend",
            "sess_xyz",
            Some(b"page_buff_0"),
            2,
            1,
        )
        .unwrap();
        let req_fields = p::decode(&raw_rec_req).unwrap();
        assert_eq!(opt_str(&req_fields, 1).unwrap().as_deref(), Some("开心"));
        assert_eq!(opt_str(&req_fields, 2).unwrap().as_deref(), Some("wxid_friend"));
        assert_eq!(opt_str(&req_fields, 3).unwrap().as_deref(), Some("sess_xyz"));
        assert!(p::optional_data(&req_fields, 4).unwrap().is_none());
        assert_eq!(opt_bytes(&req_fields, 5).unwrap().as_deref(), Some(b"page_buff_0".as_slice()));
        assert_eq!(opt_u32(&req_fields, 6).unwrap(), Some(2));
        assert_eq!(opt_u32(&req_fields, 9).unwrap(), Some(1));

        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let emoji_item = p::message(&[
            p::bytes(1, b"0123456789abcdef"),
            p::bytes(2, b"https://cdn.example/e.gif"),
            p::bytes(5, b"https://cdn.example/enc.bin"),
            p::bytes(6, b"00112233445566778899aabbccddeeff"),
            p::bytes(8, b"https://cdn.example/extern.wxgf"),
        ])
        .unwrap();
        let rec_entry = p::message(&[p::bytes(1, &emoji_item), p::bytes(2, "开心".as_bytes())]).unwrap();
        let raw_rec = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &rec_entry),
            p::bytes(3, b"sess_xyz"),
            p::bytes(4, b"page_buff_1"),
        ])
        .unwrap();
        let rec_reply = decode_recommend_panel_emoji_reply(&p::decode(&raw_rec).unwrap()).unwrap();
        assert!(rec_reply.has_more);
        assert_eq!(rec_reply.session_id.as_deref(), Some("sess_xyz"));
        assert_eq!(rec_reply.next_cursor_base64, Some(STANDARD.encode(b"page_buff_1")));
        assert_eq!(rec_reply.items.len(), 1);
        assert_eq!(rec_reply.items[0].encrypt_url.as_deref(), Some("https://cdn.example/enc.bin"));
        assert_eq!(rec_reply.items[0].aes_key.as_deref(), Some("00112233445566778899aabbccddeeff"));
        assert_eq!(rec_reply.items[0].extern_url.as_deref(), Some("https://cdn.example/extern.wxgf"));

        // 2b. WebSearch emoticon fallback JSON extraction
        let ws_json = r#"{"data":{"items":[{"md5":"abcd1234","thumb":"https://cdn.example/t.png","encryptUrl":"https://cdn.example/enc2","aesKey":"11223344556677889900aabbccddeeff","desc":"开心"}]}}"#;
        let ws_raw = p::message(&[p::bytes(1, &base_ok), p::bytes(3, ws_json.as_bytes())]).unwrap();
        let ws_reply = decode_websearch_emoticon_reply(&ws_raw, Some("sess_ws")).unwrap();
        assert_eq!(ws_reply.items.len(), 1);
        assert_eq!(ws_reply.items[0].md5, "abcd1234");
        assert_eq!(ws_reply.items[0].thumb_url.as_deref(), Some("https://cdn.example/t.png"));
        assert_eq!(ws_reply.items[0].encrypt_url.as_deref(), Some("https://cdn.example/enc2"));
        assert_eq!(ws_reply.items[0].aes_key.as_deref(), Some("11223344556677889900aabbccddeeff"));
        assert_eq!(ws_reply.items[0].meaning, "开心");

        // 3. MyRedPacketSingleCover + FinderJumpInfo exact wire tags
        let jump_info = p::message(&[
            p::bytes(4, "新春限定封面".as_bytes()),
            p::bytes(6, r#"{"packet_id":"pkt_9988","title":"新春封面JSON"}"#.as_bytes()),
            p::bytes(19, b"jump_1"),
            p::bytes(39, "立即领取".as_bytes()),
        ])
        .unwrap();
        let cover_msg = p::message(&[
            p::bytes(1, b"https://cdn.example/cover.png"),
            p::bytes(2, b"https://support.weixin.qq.com/cgi-bin/mmsupport-bin/showredpacket?receiveuri=abc"),
            p::uint(3, 12),
            p::bytes(4, &jump_info),
        ])
        .unwrap();
        let cover_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &cover_msg)]).unwrap();
        let covers = decode_my_red_packet_covers(&p::decode(&cover_resp).unwrap()).unwrap();
        assert_eq!(covers.len(), 1);
        assert_eq!(covers[0].title, "新春限定封面");
        assert_eq!(covers[0].thumb_url.as_deref(), Some("https://cdn.example/cover.png"));
        assert_eq!(covers[0].remain, 12);
        assert_eq!(covers[0].packet_id.as_deref(), Some("pkt_9988"));
        assert_eq!(covers[0].button_text.as_deref(), Some("立即领取"));

        // 4. BatchModContactTypeResponse per-item ret validation
        let op_ok = p::message(&[p::bytes(1, b"wxid_a"), p::uint(2, 0x800000), p::uint(3, 1)]).unwrap();
        let res_ok = p::message(&[p::int32(1, 0), p::bytes(2, &op_ok)]).unwrap();
        let resp_ok = p::message(&[p::bytes(1, &base_ok), p::uint(2, 1), p::bytes(3, &res_ok)]).unwrap();
        assert!(validate_batch_mod_contact_type_response(&p::decode(&resp_ok).unwrap(), &[0x800000]).unwrap().is_empty());

        let op_fail = p::message(&[p::bytes(1, b"wxid_a"), p::uint(2, 0x10000), p::uint(3, 1)]).unwrap();
        let res_fail = p::message(&[p::int32(1, -1), p::bytes(2, &op_fail)]).unwrap();
        let resp_partial = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(2, 2),
            p::bytes(3, &res_ok),
            p::bytes(3, &res_fail),
        ])
        .unwrap();
        assert_eq!(
            validate_batch_mod_contact_type_response(&p::decode(&resp_partial).unwrap(), &[0x800000, 0x10000]).unwrap(),
            vec![0x10000]
        );

        let resp_empty = p::message(&[p::bytes(1, &base_ok)]).unwrap();
        assert_eq!(
            validate_batch_mod_contact_type_response(&p::decode(&resp_empty).unwrap(), &[0x800000]).unwrap(),
            vec![0x800000]
        );

        // 5. WebTranslateH5 & SnsWithTa XML helpers
        let trans_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(2, 1),
            p::bytes(3, "你好世界".as_bytes()),
            p::int32(4, 0),
            p::bytes(5, "微信翻译".as_bytes()),
            p::bytes(6, b"zh_CN"),
        ])
        .unwrap();
        let tr = decode_web_translate_h5_resp(&trans_resp).unwrap();
        assert_eq!(tr.targets, vec!["你好世界"]);
        assert_eq!(tr.brand_wording.as_deref(), Some("微信翻译"));

        let (desc, thumb) = decode_sns_with_ta_xml(
            "<TimelineObject><contentDesc>和TA的回忆</contentDesc><ContentObject><mediaList><media><thumb>https://cdn.example/a.jpg</thumb></media></mediaList></ContentObject></TimelineObject>",
        );
        assert_eq!(desc, "和TA的回忆");
        assert_eq!(thumb.as_deref(), Some("https://cdn.example/a.jpg"));

        // 6. ForcePush, FacingChatRoom, RadarSearch, MobileContacts, FavSpaceInfo, SubscribeMsg, InvoiceTitle
        let fp_item = p::message(&[
            p::bytes(1, b"wxid_a@wxid_forcepush"),
            p::uint(2, 1734400000),
            p::uint(3, 1734410800),
            p::bytes(4, "紧急会议".as_bytes()),
            p::bytes(5, b"https://cdn.example/a.png"),
            p::bytes(6, b"wxid_a"),
        ])
        .unwrap();
        let fp_resp = p::decode(&p::message(&[p::bytes(1, &base_ok), p::bytes(2, &fp_item)]).unwrap()).unwrap();
        let fp_list = decode_force_push_list_resp(&fp_resp).unwrap();
        assert_eq!(fp_list.len(), 1);
        assert_eq!(fp_list[0].username, "wxid_a");
        assert_eq!(fp_list[0].desc, "紧急会议");

        let fc_member = p::message(&[p::bytes(1, b"wxid_u1"), p::bytes(2, "小王".as_bytes())]).unwrap();
        let fc_resp = p::decode(
            &p::message(&[
                p::bytes(1, &base_ok),
                p::bytes(2, b"tkt_face"),
                p::bytes(4, &fc_member),
                p::bytes(5, b"9988@chatroom"),
            ])
            .unwrap(),
        )
        .unwrap();
        let fc = decode_facing_chatroom_resp(&fc_resp).unwrap();
        assert_eq!(fc.chatroom_name.as_deref(), Some("9988@chatroom"));
        assert_eq!(fc.members.len(), 1);

        let rd_member = p::message(&[
            p::bytes(1, b"wxid_r1"),
            p::uint(2, 12),
            p::bytes(3, "附近同学".as_bytes()),
        ])
        .unwrap();
        let rd_resp = p::decode(
            &p::message(&[
                p::bytes(1, &base_ok),
                p::bytes(2, b"tkt_radar"),
                p::uint(3, 1),
                p::bytes(5, &rd_member),
            ])
            .unwrap(),
        )
        .unwrap();
        let rd = decode_radar_search_resp(&rd_resp).unwrap();
        assert_eq!(rd.members.len(), 1);
        assert_eq!(rd.members[0].distance, 12);

        let mf_entry = p::message(&[
            p::bytes(1, b"wxid_m1"),
            p::bytes(2, "通信录好友".as_bytes()),
            p::bytes(3, b"e10adc3949ba59abbe56e057f20f883e"),
        ])
        .unwrap();
        let mf_resp = p::decode(&p::message(&[p::bytes(1, &base_ok), p::bytes(3, &mf_entry)]).unwrap()).unwrap();
        let mf = decode_get_mfriend_resp(&mf_resp).unwrap();
        assert_eq!(mf.friends.len(), 1);
        assert_eq!(mf.friends[0].username, "wxid_m1");

        let fav_resp = p::decode(
            &p::message(&[
                p::bytes(1, &base_ok),
                p::uint(2, 1024 * 1024 * 50),
                p::uint(3, 1024 * 1024 * 2048),
                p::uint(4, 25 * 1024 * 1024),
            ])
            .unwrap(),
        )
        .unwrap();
        let fav = decode_fav_space_info_resp(&fav_resp).unwrap();
        assert_eq!(fav.used_size, 1024 * 1024 * 50);
        assert_eq!(fav.total_size, 1024 * 1024 * 2048);

        let sub_item = p::message(&[
            p::bytes(1, b"tpl_1"),
            p::bytes(4, "快递通知".as_bytes()),
            p::uint(8, 1),
        ])
        .unwrap();
        let sub_resp = p::decode(
            &p::message(&[p::bytes(1, &base_ok), p::bytes(2, &sub_item), p::uint(9, 1)]).unwrap(),
        )
        .unwrap();
        let sub = decode_subscribe_msg_resp(&sub_resp).unwrap();
        assert!(sub.is_open);
        assert_eq!(sub.items.len(), 1);

        let inv_json = r#"{"invoice_info":[{"group_id":7,"type":"0","title":"某某科技有限公司","taxNumber":"91440300MA5D"}]}"#;
        let inv_items = parse_invoice_items_from_json(inv_json);
        assert_eq!(inv_items.len(), 1);
        assert_eq!(inv_items[0].id, 7);

        let kv_bare = r#"{"user_info_list":[{"group_key":"invoice_info","group_id":12,"group_info_list":[{"key":"type","value":"0"},{"key":"title","value":"示例集团"},{"key":"tax_number","value":"91310000123456"},{"key":"bank_account","value":"622200001111"}]}]}"#;
        let kv_bare_items = parse_invoice_items_from_json(kv_bare);
        assert_eq!(kv_bare_items.len(), 1);
        assert_eq!(kv_bare_items[0].id, 12);
        assert_eq!(kv_bare_items[0].title, "示例集团");
        assert_eq!(kv_bare_items[0].tax_number, "91310000123456");
        assert_eq!(kv_bare_items[0].bank_account, "622200001111");

        let kv_prefixed = r#"{"user_info_list":[{"group_key":"invoice_info","group_id":19,"group_info_list":[{"key":"invoice_info.title","value":"前缀公司"},{"key":"invoice_info.tax_number","value":"911100009999"}]}]}"#;
        let kv_prefixed_items = parse_invoice_items_from_json(kv_prefixed);
        assert_eq!(kv_prefixed_items.len(), 1);
        assert_eq!(kv_prefixed_items[0].id, 19);
        assert_eq!(kv_prefixed_items[0].title, "前缀公司");
        assert_eq!(kv_prefixed_items[0].tax_number, "911100009999");
        assert_eq!(inv_items.len(), 1);
        assert_eq!(inv_items[0].id, 7);
        assert_eq!(inv_items[0].tax_number, "91440300MA5D");
    }
}
