//! Tier 2 WeChat ecosystem protocol adapters:
//! Official Account profiles, Global WebSearch, TextStatus, Ting Audio, Finder browsing,
//! WeRun/CardPack (read-only), and Chat Migration QR inspection.

use anyhow::{ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use wechat_ext_rpc::{
    h5_auth_body, ExtensionRpcSession, ExtensionService, ExtensionServiceRejected, H5_AUTH_CGI,
    H5_AUTH_PATH,
};
use wechat_protocol::{protobuf as p, AccountState, MAX_MESSAGE_BYTES};

use crate::pb_helpers::{
    base_req_for, boolean, build_oplog_request, call_cgi_ios_first, call_cgi_with_ios_fallback,
    check_base_response,
    decode_oplog_response_checked, decode_sk_or_utf8, double, opt_bytes, opt_i32, opt_str,
    opt_u32, opt_u64, repeated_bytes, sk_string, IOS_CLIENT_VERSION,
};

// --- CGI Constants (verified against WeChat 8.0.81 master CGI table) ---
pub const BIZ_PROFILE_V2_CGI: u16 = 2899;
pub const BIZ_PROFILE_V2_PATH: &str = "/cgi-bin/mmbiz-bin/bizattr/bizprofilev2";
pub const GET_CONTACT_CGI: u16 = 182;
pub const GET_CONTACT_PATH: &str = "/cgi-bin/micromsg-bin/getcontact";
pub const SEARCH_CONTACT_CGI: u16 = 106;
pub const SEARCH_CONTACT_PATH: &str = "/cgi-bin/micromsg-bin/searchcontact";
pub const VERIFY_USER_CGI: u16 = 137;
pub const VERIFY_USER_PATH: &str = "/cgi-bin/micromsg-bin/verifyuser";
pub const OPLOG_CGI: u16 = 681;
pub const OPLOG_PATH: &str = "/cgi-bin/micromsg-bin/oplog";
// Verified via REA on WeChat 8.0.81 CContactOPLog::add_DeleteContact: CmdId = 4 (DelContact), not 7.
pub const DEL_CONTACT_CMD_ID: u32 = 4;

pub const H5_EXT_TRANSFER_CGI: u16 = 6673;
pub const H5_EXT_TRANSFER_PATH: &str = "/cgi-bin/micromsg-bin/transfer/h5exttransfer";
pub const H5_TRANSFER_CONTROL_DEFAULT: u64 = 400;
pub const H5_SEARCH_URL: &str = "weixin://resourceid/Search";
pub const WEB_SEARCH_CLI_VERSION: u32 = 80214302;

pub const MM_WEB_SEARCH_CGI: u16 = 719;
pub const MM_WEB_SEARCH_PATH: &str = "/cgi-bin/micromsg-bin/mmwebsearch";
pub const MM_PC_WEB_SEARCH_CGI: u16 = 6423;
pub const MM_PC_WEB_SEARCH_PATH: &str = "/cgi-bin/mmsearch-bin/mmpcwebsearch";
pub const SEARCH_GUIDE_CGI: u16 = 1048;
pub const SEARCH_GUIDE_PATH: &str = "/cgi-bin/mmsearch-bin/searchguide";
pub const SEARCH_SUGGEST_CGI: u16 = 1161;
pub const SEARCH_SUGGEST_PATH: &str = "/cgi-bin/mmsearch-bin/searchsuggestion";
pub const ACCOUNT_WEB_SEARCH_CGI: u16 = 13348;
pub const ACCOUNT_WEB_SEARCH_PATH: &str = "/cgi-bin/mmsearch-bin/accountwebsearch";
pub const WEB_FINDER_SEARCH_CGI: u16 = 11451;
pub const WEB_FINDER_SEARCH_PATH: &str = "/cgi-bin/mmsearch-bin/mmwebfindersearch";
pub const PARDUS_SEARCH_CGI: u16 = 1076;
pub const PARDUS_SEARCH_PATH: &str = "/cgi-bin/mmsearch-bin/pardussearch";
pub const WEB_SEARCH_CONFIG_CGI: u16 = 1948;
pub const WEB_SEARCH_CONFIG_PATH: &str = "/cgi-bin/mmsearch-bin/websearchconfig";
pub const SEARCH_WEB_QUERY_CGI: u16 = 2975;
pub const SEARCH_WEB_QUERY_PATH: &str = "/cgi-bin/mmsearch-bin/searchwebquery";
pub const SNS_SEARCH_OBJECT_CGI: u16 = 9825;
pub const SNS_SEARCH_OBJECT_PATH: &str = "/cgi-bin/micromsg-bin/mmsnssearchobject";
pub const SEARCH_GET_TTS_INFO_CGI: u16 = 24997;
pub const SEARCH_GET_TTS_INFO_PATH: &str = "/cgi-bin/mmsearch-bin/getttsinfo";
pub const SEARCH_BAIKE_TTS_INFO_CGI: u16 = 27451;
pub const SEARCH_BAIKE_TTS_INFO_PATH: &str = "/cgi-bin/mmsearch-bin/searchbaike/baike_tts_info";
pub const SEARCH_BAIKE_TTS_PLAY_CGI: u16 = 29764;
pub const SEARCH_BAIKE_TTS_PLAY_PATH: &str = "/cgi-bin/mmsearch-bin/searchbaike/baike_tts_play";

pub const TOPSTORY_WEB_RECOMMEND_CGI: u16 = 1943;
pub const TOPSTORY_WEB_RECOMMEND_PATH: &str = "/cgi-bin/mmsearch-bin/mmwebrecommend";
pub const TOPSTORY_RECOMMEND_FLOW_CGI: u16 = 8325;
pub const TOPSTORY_RECOMMEND_FLOW_PATH: &str = "/cgi-bin/mmsearch-bin/searchrecommendflow";
pub const TOPSTORY_FINDER_FLOW_CGI: u16 = 7017;
pub const TOPSTORY_FINDER_FLOW_PATH: &str = "/cgi-bin/micromsg-bin/findertopstoryflow";
pub const TOPSTORY_BIZ_RECOMMEND_CGI: u16 = 4326;
pub const TOPSTORY_BIZ_RECOMMEND_PATH: &str = "/cgi-bin/mmbiz-bin/timeline/getrecommendfeedsv2";
pub const TOPSTORY_CLOSE_RECOMMEND_CGI: u16 = 4393;
pub const TOPSTORY_CLOSE_RECOMMEND_PATH: &str = "/cgi-bin/mmsearch-bin/usercloserecommend";
pub const TOPSTORY_COLIKE_POST_CGI: u16 = 2534;
pub const TOPSTORY_COLIKE_POST_PATH: &str = "/cgi-bin/mmsearch-bin/colikepost";
pub const TOPSTORY_POST_COMMENT_CGI: u16 = 2906;
pub const TOPSTORY_POST_COMMENT_PATH: &str = "/cgi-bin/mmsearch-bin/topstorypluginpostcomment";
pub const TOPSTORY_SET_COMMENT_CGI: u16 = 2802;
pub const TOPSTORY_SET_COMMENT_PATH: &str = "/cgi-bin/mmsearch-bin/topstorypluginsetcomment";
pub const TOPSTORY_GET_COLIKE_BLOCK_LIST_CGI: u16 = 2748;
pub const TOPSTORY_GET_COLIKE_BLOCK_LIST_PATH: &str = "/cgi-bin/mmsearch-bin/getcolikeblocklist";
pub const TOPSTORY_COLIKE_BLOCK_CGI: u16 = 2859;
pub const TOPSTORY_COLIKE_BLOCK_PATH: &str = "/cgi-bin/mmsearch-bin/colikeblock";

pub const MOD_TEXT_STATUS_CGI: u16 = 5293;
pub const MOD_TEXT_STATUS_PATH: &str = "/cgi-bin/micromsg-bin/modtextstatus";

pub const TING_DISCOVER_CGI: u16 = 11780;
pub const TING_DISCOVER_PATH: &str = "/cgi-bin/mmlistenappsvr/discover";
pub const TING_AUDIO_DISCOVER_CGI: u16 = 4369;
pub const TING_AUDIO_DISCOVER_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiodiscover";
pub const TING_USER_PAGE_CGI: u16 = 11775;
pub const TING_USER_PAGE_PATH: &str = "/cgi-bin/mmlistenappsvr/listenuserpage";
pub const TING_AUDIO_USER_PAGE_CGI: u16 = 8166;
pub const TING_AUDIO_USER_PAGE_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiouserpage";
pub const TING_CATEGORIES_CGI: u16 = 6264;
pub const TING_CATEGORIES_PATH: &str = "/cgi-bin/mmlistenappsvr/listencategories";
pub const TING_FEED_CGI: u16 = 6493;
pub const TING_FEED_PATH: &str = "/cgi-bin/mmlistenappsvr/listenfeed";
pub const TING_CATEGORY_FEED_CGI: u16 = 10345;
pub const TING_CATEGORY_FEED_PATH: &str = "/cgi-bin/mmlistenappsvr/listencategoryfeed";
pub const TING_PLAY_CGI: u16 = 9409;
pub const TING_PLAY_PATH: &str = "/cgi-bin/mmlistenappsvr/listenplay";
pub const TING_TTS_PLAY_CGI: u16 = 10120;
pub const TING_TTS_PLAY_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiottsplay";
pub const TING_LYRIC_CGI: u16 = 5950;
pub const TING_LYRIC_PATH: &str = "/cgi-bin/mmlistenappsvr/listengetlyric";
pub const TING_TTS_CGI: u16 = 20406;
pub const TING_TTS_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiogetttsinfo";
pub const TING_SEARCH_CGI: u16 = 7253;
pub const TING_SEARCH_PATH: &str = "/cgi-bin/mmlistenappsvr/listensearch";
pub const TING_LISTEN_ITEM_CGI: u16 = 8167;
pub const TING_LISTEN_ITEM_PATH: &str = "/cgi-bin/mmlistenappsvr/listenitem";
pub const TING_LIKE_CGI: u16 = 7310;
pub const TING_LIKE_PATH: &str = "/cgi-bin/mmlistenappsvr/like";
pub const TING_ADD_TO_PLAYLIST_CGI: u16 = 10585;
pub const TING_ADD_TO_PLAYLIST_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaddtoplaylist";
pub const TING_SUBSCRIBE_CGI: u16 = 9876;
pub const TING_SUBSCRIBE_PATH: &str = "/cgi-bin/mmlistenappsvr/listensubscribe";
pub const TING_SEARCH_SUG_CGI: u16 = 8355;
pub const TING_SEARCH_SUG_PATH: &str = "/cgi-bin/mmlistenappsvr/listensearchsug";
pub const TING_COMMENT_INFO_CGI: u16 = 8141;
pub const TING_COMMENT_INFO_PATH: &str = "/cgi-bin/mmlistenappsvr/listencommentinfo";
pub const TING_AUDIO_MODIFY_FEED_LIST_CGI: u16 = 26473;
pub const TING_AUDIO_MODIFY_FEED_LIST_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiomodifyfeedlist";
pub const TING_SYNC_CGI: u16 = 10541;
pub const TING_SYNC_PATH: &str = "/cgi-bin/mmlistenappsvr/listensync";
pub const TING_NEW_SYNC_CGI: u16 = 23111;
pub const TING_NEW_SYNC_PATH: &str = "/cgi-bin/mmlistenappsvr/listennewsync";
pub const TING_GET_USER_CONFIG_CGI: u16 = 7324;
pub const TING_GET_USER_CONFIG_PATH: &str = "/cgi-bin/mmlistenappsvr/listengetuserconfig";
pub const TING_REPLACE_USER_CONFIG_CGI: u16 = 7183;
pub const TING_REPLACE_USER_CONFIG_PATH: &str = "/cgi-bin/mmlistenappsvr/listenreplaceuserconfig";

pub const FINDER_SEARCH_CGI: u16 = 3820;
pub const FINDER_SEARCH_PATH: &str = "/cgi-bin/micromsg-bin/findersearch";
pub const FINDER_USER_PAGE_CGI: u16 = 3736;
pub const FINDER_USER_PAGE_PATH: &str = "/cgi-bin/micromsg-bin/finderuserpage";
pub const FINDER_USER_PAGE_PREVIEW_CGI: u16 = 6611;
pub const FINDER_USER_PAGE_PREVIEW_PATH: &str = "/cgi-bin/micromsg-bin/finderuserpagepreview";
pub const FINDER_COMMENTS_CGI: u16 = 3763;
pub const FINDER_COMMENTS_PATH: &str = "/cgi-bin/micromsg-bin/findergetcommentdetail";
pub const FINDER_PC_COMMENTS_ROUTE: &str = "/cgi-bin/micromsg-bin/pc_findergetcommentdetail";
pub const FINDER_PC_COMMENTS_CMD: u64 = 5259;
pub const FINDER_FAV_CGI: u16 = 3515;
pub const FINDER_FAV_PATH: &str = "/cgi-bin/micromsg-bin/finderfav";

pub const WERUN_ADD_LIKE_CGI: u16 = 1041;
pub const WERUN_ADD_LIKE_PATH: &str = "/cgi-bin/mmbiz-bin/rank/addlike";
pub const WERUN_RANK_LIKE_CGI: u16 = 1042;
pub const WERUN_RANK_LIKE_PATH: &str = "/cgi-bin/mmbiz-bin/rank/getuserranklike";
pub const WERUN_RANK_CGI: u16 = 1043;
pub const WERUN_RANK_PATH: &str = "/cgi-bin/mmbiz-bin/rank/getuserrankdetail";
pub const WERUN_APP_USERNAME: &str = "gh_43f2581f6fd6";
pub const CARD_PACK_LIST_CGI: u16 = 1054;
pub const CARD_PACK_LIST_PATH: &str = "/cgi-bin/micromsg-bin/getcardslayout";
pub const CARD_HOMEPAGE_CGI: u16 = 1164;
pub const CARD_HOMEPAGE_PATH: &str = "/cgi-bin/mmbiz-bin/card/getcardshomepage";

// ============================================================================
// 1. Official Account Profile (BizProfileV2)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BizArticleItem {
    pub title: String,
    pub digest: String,
    pub content_url: String,
    pub cover_url: Option<String>,
    pub cover_url_square: Option<String>,
    pub author: Option<String>,
    pub create_time: u32,
    pub group_id: u64,
    pub item_index: u32,
    pub item_show_type: u32,
    pub read_num: u32,
    pub like_num: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BizMenuButton {
    pub id: u32,
    pub button_type: u32,
    pub name: String,
    pub key: String,
    pub value: String,
    pub act_type: u32,
    pub show_icon_type: u32,
    pub native_url: Option<String>,
    pub sub_buttons: Vec<BizMenuButton>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_mini_app_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_mini_app_username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_mini_app_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_mini_app_scene: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_mini_app_version_type: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_h5_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ecs_native_uri: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BizProfileReply {
    pub username: String,
    pub nickname: Option<String>,
    pub brand_icon_url: Option<String>,
    pub service_type: u32,
    pub original_article_count: u32,
    pub friend_subscribe_count: u32,
    pub original_content_str: Option<String>,
    pub friend_subscribe_str: Option<String>,
    pub signature: Option<String>,
    pub verify_info: Option<String>,
    pub is_verified: bool,
    pub region: Option<String>,
    pub is_subscribed: bool,
    pub articles: Vec<BizArticleItem>,
    pub menu_buttons: Vec<BizMenuButton>,
    pub next_offset_base64: Option<String>,
    pub has_more: bool,
}

pub fn encode_biz_profile_v2_req_with_base(
    state: &AccountState,
    biz_username: &str,
    offset: &[u8],
    page_size: u32,
    ios: bool,
) -> Result<Vec<u8>> {
    ensure!(!biz_username.trim().is_empty() && biz_username.len() <= 128, "invalid_biz_username");
    // WeChat 8.0.81 BrandAttrMgr -fetchProfileFirstPkg: uses actionType=0 (ALL: baseInfo+serviceInfo+msgList)
    // and pagination uses actionType=1 (MSG_LIST).
    let action_type = if offset.is_empty() { 0 } else { 1 };
    let biz_session_id = wechat_protocol::wire::unix_time().unwrap_or(0);
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, biz_username.trim().as_bytes()),
        p::uint(3, action_type),
        p::bytes(4, offset),
        p::uint(5, u64::from(page_size.clamp(1, 30))),
        p::uint(7, u64::from(biz_session_id)),
        p::uint(8, 126),
    ])
}

pub fn encode_biz_profile_v2_req(
    state: &AccountState,
    biz_username: &str,
    offset: &[u8],
    page_size: u32,
) -> Result<Vec<u8>> {
    encode_biz_profile_v2_req_with_base(state, biz_username, offset, page_size, false)
}

fn decode_biz_menu_button(raw: &[u8], depth: u8) -> Option<BizMenuButton> {
    if depth > 3 {
        return None;
    }
    let bf = p::decode(raw).ok()?;
    let name = opt_str(&bf, 3).ok().flatten().unwrap_or_default();
    if name.is_empty() {
        return None;
    }
    let mut sub_buttons = Vec::new();
    for sb in repeated_bytes(&bf, 6) {
        if let Some(sub) = decode_biz_menu_button(sb, depth + 1) {
            sub_buttons.push(sub);
        }
    }
    let mut ecs_mini_app_id = None;
    let mut ecs_mini_app_username = None;
    let mut ecs_mini_app_path = None;
    let mut ecs_mini_app_scene = None;
    let mut ecs_mini_app_version_type = None;
    let mut ecs_h5_url = None;
    let mut ecs_native_uri = None;
    if let Ok(Some(ecs_raw)) = opt_bytes(&bf, 10) {
        if let Ok(ef) = p::decode(ecs_raw) {
            // MpEcsJumpInfo: 2=jumpInfo(EcsJumpInfo), 3=shopAppid
            let shop_appid = opt_str(&ef, 3).ok().flatten().filter(|s| !s.is_empty());
            if let Ok(Some(ji_raw)) = opt_bytes(&ef, 2) {
                if let Ok(jf) = p::decode(ji_raw) {
                    // EcsJumpInfo: 2=miniAppInfo, 3=liteAppInfo, 4=html5Info, 6=nativeInfo
                    if let Ok(Some(ma_raw)) = opt_bytes(&jf, 2) {
                        if let Ok(mf) = p::decode(ma_raw) {
                            ecs_mini_app_id = opt_str(&mf, 1)
                                .ok()
                                .flatten()
                                .filter(|s| !s.is_empty())
                                .or_else(|| shop_appid.clone());
                            ecs_mini_app_username =
                                opt_str(&mf, 2).ok().flatten().filter(|s| !s.is_empty());
                            ecs_mini_app_path =
                                opt_str(&mf, 3).ok().flatten().filter(|s| !s.is_empty());
                            ecs_mini_app_scene = opt_u32(&mf, 4).ok().flatten();
                            ecs_mini_app_version_type = opt_u32(&mf, 6).ok().flatten();
                        }
                    }
                    if let Ok(Some(h5_raw)) = opt_bytes(&jf, 4) {
                        if let Ok(hf) = p::decode(h5_raw) {
                            ecs_h5_url = opt_str(&hf, 1).ok().flatten().filter(|s| !s.is_empty());
                        }
                    }
                    if ecs_h5_url.is_none() {
                        if let Ok(Some(la_raw)) = opt_bytes(&jf, 3) {
                            if let Ok(lf) = p::decode(la_raw) {
                                ecs_h5_url =
                                    opt_str(&lf, 4).ok().flatten().filter(|s| !s.is_empty());
                            }
                        }
                    }
                    if let Ok(Some(nat_raw)) = opt_bytes(&jf, 6) {
                        if let Ok(nf) = p::decode(nat_raw) {
                            ecs_native_uri =
                                opt_str(&nf, 1).ok().flatten().filter(|s| !s.is_empty());
                        }
                    }
                }
            }
        }
    }
    Some(BizMenuButton {
        id: opt_u32(&bf, 1).ok().flatten().unwrap_or(0),
        button_type: opt_u32(&bf, 2).ok().flatten().unwrap_or(0),
        name,
        key: opt_str(&bf, 4).ok().flatten().unwrap_or_default(),
        value: opt_str(&bf, 5).ok().flatten().unwrap_or_default(),
        act_type: opt_u32(&bf, 7).ok().flatten().unwrap_or(0),
        show_icon_type: opt_u32(&bf, 9).ok().flatten().unwrap_or(0),
        native_url: opt_str(&bf, 8).ok().flatten(),
        sub_buttons,
        ecs_mini_app_id,
        ecs_mini_app_username,
        ecs_mini_app_path,
        ecs_mini_app_scene,
        ecs_mini_app_version_type,
        ecs_h5_url,
        ecs_native_uri,
    })
}

/// True for opaque base64/binary tokens (e.g. `BizNameCard.signature`) that must never be shown as a bio.
pub(crate) fn is_likely_base64_blob(s: &str) -> bool {
    let t = s.trim();
    t.len() >= 24
        && !t.contains(' ')
        && t.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '=' | '_' | '-'))
}

pub fn decode_biz_profile_v2_resp(raw: &[u8], biz_username: &str) -> Result<BizProfileReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "biz_profile_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;

    let mut service_type = 0u32;
    if let Some(acct) = opt_bytes(&f, 2)? {
        if let Ok(af) = p::decode(acct) {
            // BizAccountInfo: 1=userName, 2=banType(u32), 4=userRole, 5=serviceType
            service_type = opt_u32(&af, 5)?.unwrap_or(0);
        }
    }

    let mut nickname = None;
    let mut original_content_str = None;
    let mut friend_subscribe_str = None;
    let (mut original_count, mut friend_sub, mut is_subscribed) = (0, 0, false);
    if let Some(base_info) = opt_bytes(&f, 3)? {
        let bf = p::decode(base_info)?;
        original_count = opt_u32(&bf, 1)?.unwrap_or(0);
        friend_sub = opt_u32(&bf, 2)?.unwrap_or(0);
        is_subscribed = (opt_u32(&bf, 3)?.unwrap_or(0) != 0) || (opt_u32(&bf, 9)?.unwrap_or(0) != 0);
        original_content_str = opt_str(&bf, 4)?;
        friend_subscribe_str = opt_str(&bf, 5)?;
        nickname = opt_str(&bf, 8)?;
    }

    let mut signature = None;
    if let Some(nc_bytes) = opt_bytes(&f, 23)? {
        if let Ok(nc) = p::decode(nc_bytes) {
            signature = opt_str(&nc, 2)?.filter(|s| !is_likely_base64_blob(s));
        }
    }
    let region = opt_str(&f, 25)?;

    let mut menu_buttons = Vec::new();
    if let Some(svc_info) = opt_bytes(&f, 7)? {
        if let Ok(sf) = p::decode(svc_info) {
            if let Some(menu_info) = opt_bytes(&sf, 1)? {
                if let Ok(mf) = p::decode(menu_info) {
                    for bb in repeated_bytes(&mf, 4) {
                        if let Some(btn) = decode_biz_menu_button(bb, 0) {
                            menu_buttons.push(btn);
                        }
                    }
                }
            }
        }
    }

    let mut articles = Vec::new();
    let mut next_offset_base64 = None;
    let mut has_more = false;
    if let Some(msg_list) = opt_bytes(&f, 4)? {
        let ml = p::decode(msg_list)?;
        // BizMessageList.pagingInfo is tag=5
        if let Some(paging) = opt_bytes(&ml, 5)? {
            let pf = p::decode(paging)?;
            let is_end = opt_u32(&pf, 2)?.unwrap_or(0) != 0;
            if let Some(off) = opt_bytes(&pf, 1)? {
                if !off.is_empty() {
                    next_offset_base64 = Some(STANDARD.encode(off));
                    has_more = !is_end;
                }
            }
        }
        for (msg_idx, msg_bytes) in repeated_bytes(&ml, 1).into_iter().enumerate() {
            if let Ok(mf) = p::decode(msg_bytes) {
                let comm_create_time = opt_bytes(&mf, 1)?
                    .and_then(|b| p::decode(b).ok())
                    .and_then(|cf| opt_u32(&cf, 3).ok().flatten())
                    .unwrap_or(0);
                if let Ok(Some(app_msg)) = opt_bytes(&mf, 6) {
                    if let Ok(af) = p::decode(app_msg) {
                        let (app_msg_id, base_create_time) = opt_bytes(&af, 1)?
                            .and_then(|b| p::decode(b).ok())
                            .map(|abf| {
                                (
                                    opt_u64(&abf, 1).ok().flatten().unwrap_or(0),
                                    opt_u32(&abf, 2).ok().flatten().unwrap_or(0),
                                )
                            })
                            .unwrap_or((0, 0));
                        let effective_time = if comm_create_time != 0 { comm_create_time } else { base_create_time };
                        let group_id = if app_msg_id != 0 {
                            app_msg_id
                        } else {
                            (u64::from(effective_time) << 16) | (msg_idx as u64)
                        };
                        for (detail_idx, detail_bytes) in repeated_bytes(&af, 2).into_iter().enumerate() {
                            if let Ok(df) = p::decode(detail_bytes) {
                                let title = opt_str(&df, 1)?.unwrap_or_default();
                                // BizAppMsgDetailInfo: 5=contentUrl, 6=sourceUrl, 7=coverImgUrl,
                                // 8=coverImgUrl11, 9=coverImgUrl2351, 10=itemShowType, 22=authorDesc,
                                // 32=coverImgUrl169, 33=coverImgUrl169640, 42=createTime, 49=sendTime, 67=statInfo
                                let content_url = opt_str(&df, 5)?
                                    .or(opt_str(&df, 6)?)
                                    .unwrap_or_default();
                                if !title.is_empty() && !content_url.is_empty() {
                                    let (read_num, like_num) = opt_bytes(&df, 67)?
                                        .and_then(|b| p::decode(b).ok())
                                        .map(|st| {
                                            (
                                                opt_u32(&st, 1).ok().flatten().unwrap_or(0),
                                                opt_u32(&st, 2).ok().flatten().unwrap_or(0),
                                            )
                                        })
                                        .unwrap_or((0, 0));
                                    let cover_url = opt_str(&df, 9)?
                                        .or(opt_str(&df, 7)?)
                                        .or(opt_str(&df, 32)?)
                                        .or(opt_str(&df, 33)?)
                                        .or(opt_str(&df, 8)?);
                                    let cover_url_square = opt_str(&df, 8)?
                                        .or(opt_str(&df, 7)?)
                                        .or(opt_str(&df, 32)?)
                                        .or(opt_str(&df, 9)?);
                                    let detail_time = opt_u32(&df, 42)?
                                        .or(opt_u32(&df, 49)?)
                                        .unwrap_or(effective_time);
                                    articles.push(BizArticleItem {
                                        title,
                                        digest: opt_str(&df, 2)?.unwrap_or_default(),
                                        content_url,
                                        cover_url,
                                        cover_url_square,
                                        author: opt_str(&df, 22)?,
                                        create_time: detail_time,
                                        group_id,
                                        item_index: opt_u32(&df, 4)?.unwrap_or(detail_idx as u32),
                                        item_show_type: opt_u32(&df, 10)?.unwrap_or(0),
                                        read_num,
                                        like_num,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    Ok(BizProfileReply {
        username: biz_username.to_owned(),
        nickname,
        brand_icon_url: None,
        service_type,
        original_article_count: original_count,
        friend_subscribe_count: friend_sub,
        original_content_str,
        friend_subscribe_str,
        signature,
        verify_info: None,
        is_verified: false,
        region,
        is_subscribed,
        articles,
        menu_buttons,
        next_offset_base64,
        has_more,
    })
}

pub fn apply_biz_contact_enrichment(raw: &[u8], reply: &mut BizProfileReply) -> Result<()> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let Some(first_contact) = repeated_bytes(&f, 3).into_iter().next() else {
        return Ok(());
    };
    let cf = p::decode(first_contact)?;
    let bit_mask = opt_u64(&cf, 7).ok().flatten().unwrap_or(0);
    let bit_val = opt_u64(&cf, 8).ok().flatten().unwrap_or(0);
    if (bit_mask & 1) != 0 {
        reply.is_subscribed = (bit_val & 1) != 0;
    }
    if reply.nickname.as_deref().map(str::is_empty).unwrap_or(true) {
        if let Some(nick_bytes) = opt_bytes(&cf, 2)? {
            if let Some(nick) = decode_sk_or_utf8(nick_bytes) {
                let trimmed = nick.trim();
                if !trimmed.is_empty() {
                    reply.nickname = Some(trimmed.to_owned());
                }
            }
        }
    }
    let prov = opt_str(&cf, 19)?.unwrap_or_default();
    let city = opt_str(&cf, 20)?.unwrap_or_default();
    let joined_region = [prov.as_str(), city.as_str()]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if !joined_region.is_empty() {
        reply.region = Some(joined_region);
    }
    if let Some(sig) = opt_str(&cf, 21)?.filter(|s| !s.trim().is_empty() && !is_likely_base64_blob(s)) {
        reply.signature = Some(sig);
    }
    let verify_flag = opt_u32(&cf, 24)?.unwrap_or(0);
    if (verify_flag & 0x10) != 0 || verify_flag > 8 {
        reply.is_verified = true;
    }
    if let Some(vinfo) = opt_str(&cf, 25)? {
        reply.verify_info = Some(vinfo);
        reply.is_verified = true;
    }
    if let Some(head_url) = opt_str(&cf, 39)?.or(opt_str(&cf, 40)?) {
        reply.brand_icon_url = Some(head_url);
    }
    if let Some(cust_bytes) = opt_bytes(&cf, 42)? {
        if let Ok(cust) = p::decode(cust_bytes) {
            if reply.brand_icon_url.is_none() {
                reply.brand_icon_url = opt_str(&cust, 4)?;
            }
            if let Some(ext_json) = opt_str(&cust, 2)? {
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(&ext_json) {
                    if reply.service_type == 0 {
                        if let Some(st) = val.get("ServiceType").and_then(|v| v.as_u64()) {
                            reply.service_type = st as u32;
                        }
                    }
                    if reply.verify_info.is_none() {
                        if let Some(desc) = val
                            .get("VerifySource")
                            .and_then(|v| v.get("Description"))
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        {
                            reply.verify_info = Some(desc.to_owned());
                            reply.is_verified = true;
                        }
                    }
                }
            }
        }
    }
    Ok(())
}

pub async fn fetch_biz_profile_v2_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    biz_username: &str,
    offset: &[u8],
    page_size: u32,
    before_submit: F,
) -> Result<BizProfileReply> {
    let user = biz_username.trim().to_owned();
    let user_copy = user.clone();
    let off = offset.to_vec();
    let is_first_page = off.is_empty();
    let mut reply = call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                BIZ_PROFILE_V2_CGI,
                Cow::Borrowed(BIZ_PROFILE_V2_PATH),
                encode_biz_profile_v2_req_with_base(state, &user, &off, page_size, ios)?,
            ))
        },
        move |_, raw| decode_biz_profile_v2_resp(raw, &user_copy),
        &before_submit,
    )
    .await?;

    if is_first_page {
        let user_contact = biz_username.trim().to_owned();
        if let Ok(contact_raw) = call_cgi_ios_first(
            rpc,
            |state, ios| {
                let req = p::message(&[
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::uint(2, 1),
                    p::bytes(3, &sk_string(&user_contact)?),
                ])?;
                Ok((GET_CONTACT_CGI, Cow::Borrowed(GET_CONTACT_PATH), req))
            },
            |_, raw| {
                let f = p::decode(raw)?;
                check_base_response(ExtensionService::Ecosystem, &f)?;
                Ok(raw.to_vec())
            },
            &before_submit,
        )
        .await
        {
            let _ = apply_biz_contact_enrichment(&contact_raw, &mut reply);
        }
    }
    Ok(reply)
}

async fn fetch_biz_antispam_ticket<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    user: &str,
    before_submit: &F,
) -> Option<String> {
    let u_s = user.to_owned();
    if let Ok(raw) = call_cgi_ios_first(
        rpc,
        move |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::bytes(2, &sk_string(&u_s)?),
                p::uint(3, 1),
                p::uint(5, 1),
                p::uint(6, 2),
            ])?;
            Ok((SEARCH_CONTACT_CGI, Cow::Borrowed(SEARCH_CONTACT_PATH), req))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "search_contact_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(raw.to_vec())
        },
        before_submit,
    )
    .await
    {
        if let Ok(f) = p::decode(&raw) {
            if let Ok(Some(ticket)) = opt_str(&f, 30) {
                if !ticket.trim().is_empty() {
                    return Some(ticket);
                }
            }
        }
    }
    let u_c = user.to_owned();
    if let Ok(raw) = call_cgi_ios_first(
        rpc,
        move |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::uint(2, 1),
                p::bytes(3, &sk_string(&u_c)?),
            ])?;
            Ok((GET_CONTACT_CGI, Cow::Borrowed(GET_CONTACT_PATH), req))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(raw.to_vec())
        },
        before_submit,
    )
    .await
    {
        if let Ok(f) = p::decode(&raw) {
            if let Some(first) = repeated_bytes(&f, 3).into_iter().next() {
                if let Ok(cf) = p::decode(first) {
                    if let Ok(Some(ticket)) = opt_str(&cf, 37) {
                        if !ticket.trim().is_empty() {
                            return Some(ticket);
                        }
                    }
                }
            }
        }
    }
    None
}

async fn read_biz_contact_subscribed<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    user: &str,
    before_submit: &F,
) -> Option<bool> {
    let u_c = user.to_owned();
    let raw = call_cgi_ios_first(
        rpc,
        move |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::uint(2, 1),
                p::bytes(3, &sk_string(&u_c)?),
            ])?;
            Ok((GET_CONTACT_CGI, Cow::Borrowed(GET_CONTACT_PATH), req))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(raw.to_vec())
        },
        before_submit,
    )
    .await
    .ok()?;
    let f = p::decode(&raw).ok()?;
    let first = repeated_bytes(&f, 3).into_iter().next()?;
    let cf = p::decode(first).ok()?;
    let bit_mask = opt_u64(&cf, 7).ok().flatten().unwrap_or(0);
    let bit_val = opt_u64(&cf, 8).ok().flatten().unwrap_or(0);
    if (bit_mask & 1) != 0 {
        Some((bit_val & 1) != 0)
    } else {
        None
    }
}

pub async fn set_biz_follow_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    biz_username: &str,
    follow: bool,
    before_submit: F,
) -> Result<bool> {
    let user = biz_username.trim().to_owned();
    ensure!(
        !user.is_empty() && user.len() <= 128 && !user.chars().any(char::is_whitespace),
        "invalid_biz_username"
    );
    if follow {
        let ticket = fetch_biz_antispam_ticket(rpc, &user, &before_submit).await;
        let mut last_err: Option<anyhow::Error> = None;
        let mut succeeded = false;
        for scene in [39u64, 30, 1] {
            let u_req = user.clone();
            let t_req = ticket.clone();
            let attempt = call_cgi_ios_first(
                rpc,
                move |state, ios| {
                    let mut vu_fields = vec![p::bytes(1, u_req.as_bytes()), p::bytes(2, b"")];
                    if let Some(ref tk) = t_req {
                        vu_fields.push(p::bytes(3, tk.as_bytes()));
                    }
                    vu_fields.push(p::uint(4, 0));
                    let verify_user = p::message(&vu_fields)?;
                    let scene_varint = p::varint(scene);
                    let req = p::message(&[
                        p::bytes(1, &base_req_for(state, ios)?),
                        p::uint(2, 1),
                        p::uint(3, 1),
                        p::bytes(4, &verify_user),
                        p::bytes(5, b""),
                        p::uint(6, 1),
                        p::bytes(7, &scene_varint),
                        p::uint(8, 0),
                    ])?;
                    Ok((VERIFY_USER_CGI, Cow::Borrowed(VERIFY_USER_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)
                },
                &before_submit,
            )
            .await;
            match attempt {
                Ok(()) => {
                    succeeded = true;
                    break;
                }
                Err(err) => {
                    if wechat_ext_rpc::is_session_rejected_any(&err) {
                        return Err(err);
                    }
                    last_err = Some(err);
                }
            }
        }
        if !succeeded {
            if let Some(err) = last_err {
                return Err(err);
            }
        }
        Ok(read_biz_contact_subscribed(rpc, &user, &before_submit)
            .await
            .unwrap_or(true))
    } else {
        let del_buf = p::message(&[
            p::bytes(1, &sk_string(&user)?),
            p::uint(2, 0),
            p::uint(3, 0),
            p::uint(4, 1),
        ])?;
        let body = build_oplog_request(DEL_CONTACT_CMD_ID, &del_buf)?;
        call_cgi_ios_first(
            rpc,
            move |_, _| Ok((OPLOG_CGI, Cow::Borrowed(OPLOG_PATH), body.clone())),
            |_, raw| decode_oplog_response_checked(ExtensionService::Ecosystem, raw),
            &before_submit,
        )
        .await?;
        Ok(read_biz_contact_subscribed(rpc, &user, &before_submit)
            .await
            .unwrap_or(false))
    }
}

// ============================================================================
// 2. Global WebSearch (mmsearch-bin)
// ============================================================================

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct GlobalSearchResultItem {
    pub title: String,
    pub summary: String,
    pub url: String,
    pub source: String,
    pub category: String,
    pub biz_username: Option<String>,
    #[serde(default)]
    pub icon_url: Option<String>,
    #[serde(default)]
    pub item_type: Option<String>,
    #[serde(default)]
    pub weapp_username: Option<String>,
    #[serde(default)]
    pub weapp_path: Option<String>,
    #[serde(default)]
    pub publish_time: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weapp_app_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finder_object_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finder_nonce_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finder_username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finder_decode_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_secs: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub like_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub comment_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified_info: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub price_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tag_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub is_service_account: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sns_feed_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sns_publisher: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sns_create_time: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index_value: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index_day_rate: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub index_series: Vec<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub index_timestamps: Vec<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index_date_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index_rate_sign: Option<i8>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WebSearchReply {
    pub items: Vec<GlobalSearchResultItem>,
    pub suggestions: Vec<String>,
    #[serde(default)]
    pub related_queries: Vec<String>,
    #[serde(default)]
    pub next_offset: u32,
    #[serde(default)]
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_buffer_base64: Option<String>,
}

fn encode_comm_kv_str(key: &str, val: &str) -> Result<Vec<u8>> {
    p::message(&[p::bytes(1, key.as_bytes()), p::bytes(3, val.as_bytes())])
}

fn encode_comm_kv_uint(key: &str, val: u64) -> Result<Vec<u8>> {
    p::message(&[p::bytes(1, key.as_bytes()), p::uint(2, val)])
}

fn encode_search_child_mode() -> Result<Vec<u8>> {
    // ChildMode: 1=bizSwitch, 2=weappSwitch, 3=finderSwitch, 4=childModeSwitch
    p::message(&[p::uint(1, 0), p::uint(2, 0), p::uint(3, 0), boolean(4, false)])
}

/// Map LiteTalk vertical category names to WeChat 8.0.81 `businessType` constants.
pub fn search_business_type_for_category(category: &str) -> u64 {
    match category.trim() {
        "officialAccounts" | "biz" => 1,
        "articles" | "article" => 2,
        "moments" | "timeline" => 8,
        "serviceAccounts" | "serviceAccount" => 52,
        "weapp" | "miniProgram" => 64,
        "sticker" | "emoji" => 384,
        "music" | "audio" | "ting" => 512,
        "channels" | "finder" | "video" => 4_194_304,
        "service" | "services" => 20_971_520,
        "wiki" | "baike" => 262_144,
        "novel" | "book" => 1024,
        "wxindex" | "index" | "wechatindex" => 8192,
        _ => 0,
    }
}

pub fn encode_web_search_request(
    keyword: &str,
    business_type: u64,
    scene: u32,
    search_id: &str,
    session_id: &str,
) -> Result<Vec<u8>> {
    encode_web_search_request_with_offset(keyword, business_type, scene, 0, search_id, session_id)
}

pub fn encode_web_search_request_with_offset(
    keyword: &str,
    business_type: u64,
    scene: u32,
    offset: u32,
    search_id: &str,
    session_id: &str,
) -> Result<Vec<u8>> {
    encode_web_search_request_with_ext(
        keyword,
        business_type,
        scene,
        offset,
        search_id,
        session_id,
        &[],
    )
}

pub fn encode_web_search_request_with_ext(
    keyword: &str,
    business_type: u64,
    scene: u32,
    offset: u32,
    search_id: &str,
    session_id: &str,
    extra_kv: &[(&str, &str)],
) -> Result<Vec<u8>> {
    // WebSearchRequest (WeChat 8.0.81): NO BaseRequest!
    // 1=isHomePage, 2=keyword, 3=offset, 4=businessType, 5=cliVersion, 8=scene,
    // 9=searchId, 10=sceneActionType, 15=displayPattern, 17=extReqParams, 19=language,
    // 21=sessionId, 25=darkMode, 26=childMode
    let is_home = if keyword.is_empty() && offset == 0 { 1 } else { 0 };
    let kv_net = encode_comm_kv_str("netType", "wifi")?;
    let kv_font = encode_comm_kv_str("fontSize", "1.000")?;
    let kv_height = encode_comm_kv_uint("screenHeight", 844)?;
    let child_mode = encode_search_child_mode()?;
    let mut parts = vec![
        p::uint(1, is_home),
        p::bytes(2, keyword.as_bytes()),
        p::uint(3, u64::from(offset)),
        p::uint(4, business_type),
        p::uint(5, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::uint(8, u64::from(scene)),
    ];
    if !search_id.is_empty() {
        parts.push(p::bytes(9, search_id.as_bytes()));
    }
    parts.push(p::uint(10, 1));
    parts.push(p::uint(15, 2));
    parts.push(p::bytes(17, &kv_net));
    parts.push(p::bytes(17, &kv_font));
    parts.push(p::bytes(17, &kv_height));
    for (k, v) in extra_kv {
        parts.push(p::bytes(17, &encode_comm_kv_str(k, v)?));
    }
    if business_type == 8 {
        let sns_ctrl = p::message(&[p::uint(1, 0)])?;
        parts.push(p::bytes(23, &sns_ctrl));
    }
    parts.push(p::bytes(19, b"zh_CN"));
    if !session_id.is_empty() {
        parts.push(p::bytes(21, session_id.as_bytes()));
    }
    parts.push(p::uint(26, 0));
    parts.push(p::bytes(27, &child_mode));
    p::message(&parts)
}

pub fn encode_search_guide_request(business_type: u64, scene: u32) -> Result<Vec<u8>> {
    encode_search_guide_request_with_type(business_type, scene, 0)
}

pub fn encode_search_guide_request_with_type(
    business_type: u64,
    scene: u32,
    req_type: u32,
) -> Result<Vec<u8>> {
    // SearchGuideRequest (WeChat 8.0.81): NO BaseRequest!
    // 1=scene, 2=h5Version, 4=businessType, 5=language, 7=sessionId, 9=childMode, 10=extReqParams, 11=requestId, 12=reqtype
    let ts = wechat_protocol::wire::unix_time().unwrap_or(1);
    let session_id = format!("lts-{ts}");
    let request_id = format!("ltr-{ts}-{req_type}");
    let child_mode = encode_search_child_mode()?;
    let kv_net = encode_comm_kv_str("netType", "wifi")?;
    p::message(&[
        p::uint(1, u64::from(scene)),
        p::uint(2, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::uint(4, business_type),
        p::bytes(5, b"zh_CN"),
        p::bytes(7, session_id.as_bytes()),
        p::bytes(9, &child_mode),
        p::bytes(10, &kv_net),
        p::bytes(11, request_id.as_bytes()),
        p::uint(12, u64::from(req_type)),
    ])
}

pub fn encode_web_search_config_request(scene: u32, business_type: u64) -> Result<Vec<u8>> {
    // WebSearchConfigRequest_Aff (WeChat 8.0.81, CGI 1948):
    // 1=h5Version, 2=language, 3=netType, 5=childMode, 6=configKeys, 7=scene, 8=businessType
    let child_mode = encode_search_child_mode()?;
    p::message(&[
        p::uint(1, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::bytes(2, b"zh_CN"),
        p::bytes(3, b"wifi"),
        p::bytes(5, &child_mode),
        p::bytes(6, b"discoverSearchEntry"),
        p::bytes(6, b"hotword"),
        p::bytes(6, b"websearch"),
        p::uint(7, u64::from(scene)),
        p::uint(8, business_type),
    ])
}

pub fn encode_search_web_query_request(comm_req_json: &str, request_id: &str) -> Result<Vec<u8>> {
    // SearchWebQueryRequest (WeChat 8.0.81, CGI 2975):
    // 1=commReq, 2=requestId, 3=extReqParams
    let kv_net = encode_comm_kv_str("netType", "wifi")?;
    let kv_font = encode_comm_kv_str("fontSize", "1.000")?;
    p::message(&[
        p::bytes(1, comm_req_json.as_bytes()),
        p::bytes(2, request_id.as_bytes()),
        p::bytes(3, &kv_net),
        p::bytes(3, &kv_font),
    ])
}

pub fn encode_pardus_search_request(
    query: &str,
    business_type: u64,
    scene: u32,
    session_id: &str,
    request_id: &str,
) -> Result<Vec<u8>> {
    // PardusSearchRequest (WeChat 8.0.81, CGI 1076): NO BaseRequest!
    let child_mode = encode_search_child_mode()?;
    let kv_font = encode_comm_kv_str("fontSize", "1.000")?;
    let kv_height = encode_comm_kv_uint("screenHeight", 844)?;
    let kv_net = encode_comm_kv_str("netType", "wifi")?;
    p::message(&[
        p::bytes(1, query.as_bytes()),
        p::bytes(3, session_id.as_bytes()),
        p::bytes(4, request_id.as_bytes()),
        p::uint(6, 1),
        p::uint(7, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::uint(8, 0),
        p::uint(9, u64::from(scene)),
        p::uint(10, business_type),
        p::bytes(11, &child_mode),
        p::uint(12, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::uint(13, 1),
        p::bytes(15, &kv_font),
        p::bytes(15, &kv_height),
        p::bytes(15, &kv_net),
    ])
}

fn push_unique_str(list: &mut Vec<String>, val: String, limit: usize) {
    let cleaned = clean_search_html(&val);
    if !cleaned.is_empty() && list.len() < limit && !list.iter().any(|s| s == &cleaned) {
        list.push(cleaned);
    }
}

fn push_unique_search_item(items: &mut Vec<GlobalSearchResultItem>, item: GlobalSearchResultItem) {
    if item.title.is_empty() || items.len() >= 60 {
        return;
    }
    if item.url.is_empty()
        && item.biz_username.is_none()
        && item.weapp_username.is_none()
        && item.weapp_app_id.is_none()
        && item.finder_object_id.is_none()
        && item.listen_id.is_none()
        && item.sns_feed_id.is_none()
        && item.index_value.is_none()
        && item.index_series.is_empty()
        && item.summary.trim().is_empty()
    {
        return;
    }
    if !items.iter().any(|it| {
        it.url == item.url
            && it.title == item.title
            && it.biz_username == item.biz_username
            && it.weapp_username == item.weapp_username
            && it.weapp_app_id == item.weapp_app_id
            && it.finder_object_id == item.finder_object_id
            && it.listen_id == item.listen_id
            && it.sns_feed_id == item.sns_feed_id
    }) {
        items.push(item);
    }
}

fn infer_search_item_type(
    category: &str,
    url: &str,
    biz_username: Option<&str>,
    weapp_username: Option<&str>,
    weapp_app_id: Option<&str>,
    finder_object_id: Option<&str>,
    listen_id: Option<&str>,
    is_service_account: bool,
) -> &'static str {
    if weapp_username.is_some() || weapp_app_id.is_some() {
        return if matches!(category, "shop" | "goods") { "shop" } else { "weapp" };
    }
    if finder_object_id.is_some() {
        return "channel";
    }
    if listen_id.is_some() {
        return if matches!(category, "audio" | "ting") { "audio" } else { "music" };
    }
    if biz_username.is_some() && url.is_empty() {
        return if is_service_account || matches!(category, "serviceAccounts" | "serviceAccount") {
            "serviceAccount"
        } else {
            "biz"
        };
    }
    match category {
        "officialAccounts" | "biz" => "biz",
        "serviceAccounts" | "serviceAccount" => "serviceAccount",
        "weapp" | "miniProgram" => "weapp",
        "channels" | "finder" | "video" => "channel",
        "moments" | "timeline" => "moments",
        "music" => "music",
        "audio" | "ting" => "audio",
        "sticker" | "emoji" => "sticker",
        "service" | "services" => "service",
        "wiki" | "baike" => "wiki",
        "qa" | "wenda" => "qa",
        "news" => "news",
        "shop" | "goods" => "shop",
        "novel" | "book" => "novel",
        "wxindex" | "index" | "wechatindex" => "wxindex",
        "articles" | "article" => "article",
        "web" => "web",
        _ => "web",
    }
}

fn decode_result_comm_content(raw: &[u8]) -> (String, String, String, Option<String>, String) {
    let Ok(f) = p::decode(raw) else {
        return (String::new(), String::new(), String::new(), None, String::new());
    };
    let doc_id = opt_str(&f, 1).ok().flatten().unwrap_or_default();
    let title = clean_search_html(&opt_str(&f, 2).ok().flatten().unwrap_or_default());
    let desc = clean_search_html(&opt_str(&f, 3).ok().flatten().unwrap_or_default());
    let icon_url = non_empty_http_url(opt_str(&f, 4).ok().flatten());
    let source = clean_search_html(&opt_str(&f, 5).ok().flatten().unwrap_or_default());
    (doc_id, title, desc, icon_url, source)
}

pub fn decode_pardus_search_resp(raw: &[u8], category: &str) -> Result<WebSearchReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "pardus_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    let mut suggestions = Vec::new();
    let mut related_queries = Vec::new();

    if let Some(sug_raw) = opt_bytes(&f, 3)? {
        if let Ok(sf) = p::decode(sug_raw) {
            for item_raw in repeated_bytes(&sf, 1) {
                if let Ok(itf) = p::decode(item_raw) {
                    if let Some(word) = opt_str(&itf, 1).ok().flatten() {
                        push_unique_str(&mut suggestions, word, 20);
                    }
                    if let Some(cache_json) = opt_str(&itf, 4).ok().flatten() {
                        let t = cache_json.trim();
                        if t.starts_with('{') || t.starts_with('[') {
                            if let Ok(val) = serde_json::from_str::<serde_json::Value>(t) {
                                extract_search_json_full(&val, category, &mut items, &mut suggestions, &mut related_queries);
                            }
                        }
                    }
                }
            }
        }
    }

    if let Some(rel_raw) = opt_bytes(&f, 8)? {
        if let Ok(rf) = p::decode(rel_raw) {
            for item_raw in repeated_bytes(&rf, 1) {
                if let Ok(itf) = p::decode(item_raw) {
                    if let Some(word) = opt_str(&itf, 1).ok().flatten() {
                        push_unique_str(&mut related_queries, word, 16);
                    }
                }
            }
        }
    }

    for br_raw in repeated_bytes(&f, 4) {
        let Ok(brf) = p::decode(br_raw) else { continue };
        // tag 2: BizResult
        for b_raw in repeated_bytes(&brf, 2) {
            let Ok(bf) = p::decode(b_raw) else { continue };
            let Some(cc_raw) = opt_bytes(&bf, 1).ok().flatten() else { continue };
            let (doc_id, title, desc, icon_url, source) = decode_result_comm_content(cc_raw);
            let attr_str = opt_str(&bf, 2).ok().flatten().unwrap_or_default();
            let mut biz_username = if doc_id.starts_with("gh_") { Some(doc_id) } else { None };
            if biz_username.is_none() {
                if let Some(pos) = attr_str.find("gh_") {
                    let cand: String = attr_str[pos..].chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '_').collect();
                    if cand.len() > 4 {
                        biz_username = Some(cand);
                    }
                }
            }
            push_unique_search_item(&mut items, GlobalSearchResultItem {
                title,
                summary: desc,
                url: String::new(),
                source: if source.is_empty() { "公众号".into() } else { source },
                category: category.to_owned(),
                biz_username,
                icon_url,
                item_type: Some(
                    if matches!(category, "serviceAccounts" | "serviceAccount") {
                        "serviceAccount"
                    } else {
                        "biz"
                    }
                    .into(),
                ),
                is_service_account: if matches!(category, "serviceAccounts" | "serviceAccount") {
                    Some(true)
                } else {
                    None
                },
                ..Default::default()
            });
        }
        // tag 3: WeappResult
        for w_raw in repeated_bytes(&brf, 3) {
            let Ok(wf) = p::decode(w_raw) else { continue };
            let Some(cc_raw) = opt_bytes(&wf, 1).ok().flatten() else { continue };
            let (_doc_id, title, desc, icon_url, source) = decode_result_comm_content(cc_raw);
            let uname = opt_str(&wf, 2).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
            let app_id = opt_str(&wf, 3).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
            push_unique_search_item(&mut items, GlobalSearchResultItem {
                title,
                summary: desc,
                url: String::new(),
                source: if source.is_empty() { "小程序".into() } else { source },
                category: category.to_owned(),
                icon_url,
                item_type: Some("weapp".into()),
                weapp_username: uname,
                weapp_app_id: app_id,
                ..Default::default()
            });
        }
        // tag 4: DocResult
        for d_raw in repeated_bytes(&brf, 4) {
            let Ok(df) = p::decode(d_raw) else { continue };
            let Some(cc_raw) = opt_bytes(&df, 1).ok().flatten() else { continue };
            let (_doc_id, title, desc, icon_url, source) = decode_result_comm_content(cc_raw);
            let jump_url = opt_str(&df, 2).ok().flatten().unwrap_or_default().trim().to_owned();
            let date = opt_str(&df, 3).ok().flatten().filter(|s| !s.trim().is_empty());
            let uname = opt_str(&df, 5).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
            let weapp_path = opt_str(&df, 6).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
            let biz_username = uname.as_ref().filter(|u| u.starts_with("gh_")).cloned();
            let weapp_username = uname.as_ref().filter(|u| u.ends_with("@app")).cloned();
            let item_type = infer_search_item_type(
                category,
                &jump_url,
                biz_username.as_deref(),
                weapp_username.as_deref(),
                None,
                None,
                None,
                false,
            );
            push_unique_search_item(&mut items, GlobalSearchResultItem {
                title,
                summary: desc,
                url: jump_url,
                source: if source.is_empty() { "微信文章".into() } else { source },
                category: category.to_owned(),
                biz_username,
                icon_url,
                item_type: Some(item_type.into()),
                weapp_username,
                weapp_path,
                publish_time: date,
                ..Default::default()
            });
        }
        // tag 8: PardusResult
        for p_raw in repeated_bytes(&brf, 8) {
            let Ok(pf) = p::decode(p_raw) else { continue };
            let Some(si_raw) = opt_bytes(&pf, 1).ok().flatten() else { continue };
            let (doc_id, title, desc, icon_url, source) = decode_result_comm_content(si_raw);
            let mut jump_url = String::new();
            let mut uname: Option<String> = None;
            let mut weapp_path: Option<String> = None;
            let mut weapp_app_id: Option<String> = None;
            if let Some(ai_raw) = opt_bytes(&pf, 2).ok().flatten() {
                if let Ok(af) = p::decode(ai_raw) {
                    jump_url = opt_str(&af, 2).ok().flatten().unwrap_or_default().trim().to_owned();
                    uname = opt_str(&af, 3).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
                    weapp_path = opt_str(&af, 4).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
                    weapp_app_id = opt_str(&af, 5)
                        .ok()
                        .flatten()
                        .map(|s| s.trim().to_owned())
                        .filter(|s| s.starts_with("wx") && !s.contains(char::is_whitespace));
                }
            }
            let biz_username = uname
                .as_ref()
                .filter(|u| u.starts_with("gh_"))
                .cloned()
                .or_else(|| if doc_id.starts_with("gh_") { Some(doc_id) } else { None });
            let weapp_username = uname.as_ref().filter(|u| u.ends_with("@app")).cloned();
            let item_type = infer_search_item_type(
                category,
                &jump_url,
                biz_username.as_deref(),
                weapp_username.as_deref(),
                weapp_app_id.as_deref(),
                None,
                None,
                false,
            );
            push_unique_search_item(&mut items, GlobalSearchResultItem {
                title,
                summary: desc,
                url: jump_url,
                source: if source.is_empty() { "微信搜一搜".into() } else { source },
                category: category.to_owned(),
                biz_username,
                icon_url,
                item_type: Some(item_type.into()),
                weapp_username,
                weapp_path,
                weapp_app_id,
                ..Default::default()
            });
        }
    }

    if let Some(json_str) = opt_str(&f, 9)? {
        let t = json_str.trim();
        if t.starts_with('{') || t.starts_with('[') {
            if let Ok(val) = serde_json::from_str::<serde_json::Value>(t) {
                extract_search_json_full(&val, category, &mut items, &mut suggestions, &mut related_queries);
            }
        }
    }

    Ok(WebSearchReply {
        items,
        suggestions,
        related_queries,
        next_offset: 0,
        has_more: false,
        ..Default::default()
    })
}

fn decode_search_json_or_pb(raw: &[u8], category: &str) -> Result<WebSearchReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "search_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let next_offset = opt_u32(&f, 3).ok().flatten().unwrap_or(0);
    let mut items = Vec::new();
    let mut suggestions = Vec::new();
    let mut related_queries = Vec::new();
    let mut continue_flag = false;
    for field in &f {
        if let p::Value::Bytes(b) = &field.value {
            if let Ok(text) = std::str::from_utf8(b) {
                let trimmed = text.trim();
                if trimmed.starts_with('{') || trimmed.starts_with('[') {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
                        if val.get("continueFlag").and_then(|v| v.as_u64()).unwrap_or(0) != 0
                            || val.get("hasMore").and_then(|v| v.as_bool()).unwrap_or(false)
                        {
                            continue_flag = true;
                        }
                        extract_search_json_full(&val, category, &mut items, &mut suggestions, &mut related_queries);
                    }
                }
            }
        }
    }
    if items.is_empty() {
        for field in &f {
            if let p::Value::Bytes(b) = &field.value {
                if let Ok(text) = std::str::from_utf8(b) {
                    let t = text.trim();
                    if t.starts_with('{') {
                        if let Ok(v) = serde_json::from_str::<serde_json::Value>(t) {
                            let code = v
                                .get("ret")
                                .or_else(|| v.get("retCode"))
                                .or_else(|| v.get("errCode"))
                                .and_then(|x| x.as_i64())
                                .unwrap_or(0);
                            if code != 0 {
                                return Err(anyhow::Error::new(ExtensionServiceRejected::new(
                                    ExtensionService::Ecosystem,
                                    code as i32,
                                )));
                            }
                        }
                    }
                }
            }
        }
    }
    let has_more = continue_flag || (next_offset > 0 && !items.is_empty());
    Ok(WebSearchReply {
        items,
        suggestions,
        related_queries,
        next_offset,
        has_more,
        ..Default::default()
    })
}

/// Strip HTML markup tags (e.g. `<em class="highlight">...</em>`, `<span>`, `<b>`, `<br/>`)
/// while preserving non-tag `<` characters (e.g. `"3 < 5"`), and decode common HTML entities.
pub(crate) fn clean_search_html(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'<' {
            let next = bytes.get(i + 1).copied();
            let looks_like_tag = next.is_some_and(|b| b.is_ascii_alphabetic() || b == b'/' || b == b'!');
            if looks_like_tag {
                if let Some(rel_end) = input[i + 1..].find('>') {
                    i = i + 1 + rel_end + 1;
                    continue;
                }
            }
        }
        let ch = input[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&#x27;", "'")
        .replace("&apos;", "'")
        .replace("&nbsp;", " ")
        .replace("&ldquo;", "\u{201C}")
        .replace("&rdquo;", "\u{201D}")
        .replace("&lsquo;", "\u{2018}")
        .replace("&rsquo;", "\u{2019}")
        .replace("&mdash;", "\u{2014}")
        .replace("&ndash;", "\u{2013}")
        .replace("&hellip;", "\u{2026}")
        .trim()
        .to_owned()
}

fn extract_search_json_full(
    val: &serde_json::Value,
    category: &str,
    items: &mut Vec<GlobalSearchResultItem>,
    suggestions: &mut Vec<String>,
    related_queries: &mut Vec<String>,
) {
    extract_search_json_depth(val, category, items, suggestions, related_queries, 0);
}

fn json_str_any<'a>(obj: &'a serde_json::Map<String, serde_json::Value>, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .filter_map(|k| obj.get(*k).and_then(|v| v.as_str()))
        .map(str::trim)
        .find(|s| !s.is_empty())
}

fn json_u32_any(obj: &serde_json::Map<String, serde_json::Value>, keys: &[&str]) -> Option<u32> {
    keys.iter().find_map(|k| {
        obj.get(*k).and_then(|v| {
            v.as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .or_else(|| v.as_str().and_then(|s| s.trim().parse::<u32>().ok()))
        })
    })
}

fn json_u64_any(obj: &serde_json::Map<String, serde_json::Value>, keys: &[&str]) -> Option<u64> {
    keys.iter().find_map(|k| {
        obj.get(*k).and_then(|v| {
            v.as_u64()
                .or_else(|| v.as_i64().and_then(|n| u64::try_from(n).ok()))
                .or_else(|| {
                    v.as_f64()
                        .filter(|f| f.is_finite() && *f >= 0.0)
                        .map(|f| f.round() as u64)
                })
                .or_else(|| v.as_str().and_then(|s| s.trim().replace(',', "").parse::<u64>().ok()))
        })
    })
}

fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = (y + if m <= 2 { 1 } else { 0 }) as i32;
    (year, m as u32, d as u32)
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = y - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn ymd_to_unix_utc8(y: i64, m: i64, d: i64) -> Option<u64> {
    if !(1970..=2100).contains(&y) || !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return None;
    }
    let days = days_from_civil(y, m, d);
    let secs = days * 86_400 + 4 * 3_600; // 12:00 CST (UTC+8)
    u64::try_from(secs).ok()
}

fn format_wxindex_date_label_cn(ts_secs: u64) -> Option<String> {
    if ts_secs == 0 {
        return None;
    }
    let cst_secs = (ts_secs as i64).saturating_add(8 * 3_600);
    let days = cst_secs.div_euclid(86_400);
    let (_, m, d) = civil_from_days(days);
    Some(format!("{m}月{d}日指数"))
}

fn parse_wxindex_timestamp(val: &serde_json::Value) -> Option<u64> {
    if let Some(n) = val.as_u64() {
        if (19_000_000..=29_999_999).contains(&n) {
            let y = (n / 10_000) as i64;
            let m = ((n / 100) % 100) as i64;
            let d = (n % 100) as i64;
            return ymd_to_unix_utc8(y, m, d);
        }
        return Some(if n > 10_000_000_000 { n / 1000 } else { n });
    }
    if let Some(s) = val.as_str().map(str::trim).filter(|s| !s.is_empty()) {
        if s.len() == 8 && s.bytes().all(|b| b.is_ascii_digit()) {
            let y: i64 = s[0..4].parse().ok()?;
            let m: i64 = s[4..6].parse().ok()?;
            let d: i64 = s[6..8].parse().ok()?;
            return ymd_to_unix_utc8(y, m, d);
        }
        if s.len() >= 10 && s.as_bytes().get(4) == Some(&b'-') && s.as_bytes().get(7) == Some(&b'-') {
            let y: i64 = s[0..4].parse().ok()?;
            let m: i64 = s[5..7].parse().ok()?;
            let d: i64 = s[8..10].parse().ok()?;
            return ymd_to_unix_utc8(y, m, d);
        }
        if let Ok(n) = s.parse::<u64>() {
            return Some(if n > 10_000_000_000 { n / 1000 } else { n });
        }
    }
    None
}

fn is_search_container_element(m: &serde_json::Map<String, serde_json::Value>) -> bool {
    [
        "items",
        "list",
        "docList",
        "resultList",
        "docs",
        "docUrl",
        "doc_url",
        "jumpUrl",
        "jump_url",
        "sectionName",
    ]
    .iter()
    .any(|k| m.contains_key(*k))
}

fn parse_wxindex_str_csv(raw: &str) -> Option<Vec<u64>> {
    let mut vals: Vec<u64> = raw
        .split(',')
        .filter_map(|s| s.trim().parse::<i64>().ok())
        .filter(|&n| n >= 0)
        .map(|n| n as u64)
        .collect();
    if vals.len() >= 2 {
        if vals.len() > 30 {
            vals.drain(0..(vals.len() - 30));
        }
        return Some(vals);
    }
    None
}

fn parse_nested_json_array(val: Option<&serde_json::Value>) -> Option<Vec<serde_json::Value>> {
    let val = val?;
    if let Some(arr) = val.as_array() {
        return Some(arr.clone());
    }
    if let Some(s) = val.as_str().map(str::trim).filter(|s| s.starts_with('[')) {
        if let Ok(arr) = serde_json::from_str::<Vec<serde_json::Value>>(s) {
            return Some(arr);
        }
    }
    None
}

fn extract_wxindex_points(obj: &serde_json::Map<String, serde_json::Value>) -> (Vec<u64>, Vec<u64>) {
    for k in ["wxindex_str", "wxindexStr"] {
        if let Some(raw) = obj.get(k).and_then(|v| v.as_str()) {
            if let Some(vals) = parse_wxindex_str_csv(raw) {
                return (vals, Vec::new());
            }
        }
    }
    for gk in ["group_wxindex", "groupWxindex"] {
        if let Some(arr) = parse_nested_json_array(obj.get(gk)) {
            for entry in arr {
                if let Some(m) = entry.as_object() {
                    for k in ["wxindex_str", "wxindexStr"] {
                        if let Some(raw) = m.get(k).and_then(|v| v.as_str()) {
                            if let Some(vals) = parse_wxindex_str_csv(raw) {
                                return (vals, Vec::new());
                            }
                        }
                    }
                }
            }
        }
    }
    let array_keys = [
        "data",
        "time_indexes",
        "timeIndexes",
        "trend",
        "trendList",
        "trend_list",
        "indexList",
        "index_list",
        "indexes",
        "series",
        "dataList",
        "data_list",
        "values",
        "points",
        "wxindex_list",
        "wxindexList",
        "day_index_list",
        "dayIndexList",
        "index_data",
        "indexData",
        "chartData",
        "chart_data",
        "lineData",
        "line_data",
    ];
    for k in array_keys {
        if let Some(arr) = parse_nested_json_array(obj.get(k)) {
            if arr
                .iter()
                .filter_map(|e| e.as_object())
                .any(is_search_container_element)
            {
                continue;
            }
            let mut vals = Vec::new();
            let mut ts = Vec::new();
            let mut all_have_ts = true;
            for entry in &arr {
                let t_opt = entry.as_object().and_then(|m| {
                    ["timestamp", "time", "ts", "date", "ymd", "day", "x"]
                        .iter()
                        .find_map(|tk| m.get(*tk).and_then(parse_wxindex_timestamp))
                });
                let v_opt = entry
                    .as_u64()
                    .or_else(|| entry.as_i64().and_then(|n| u64::try_from(n).ok()))
                    .or_else(|| {
                        entry
                            .as_f64()
                            .filter(|f| f.is_finite() && *f >= 0.0)
                            .map(|f| f.round() as u64)
                    })
                    .or_else(|| {
                        entry
                            .as_str()
                            .and_then(|s| s.trim().replace(',', "").parse::<u64>().ok())
                    })
                    .or_else(|| {
                        entry.as_object().and_then(|m| {
                            json_u64_any(
                                m,
                                &[
                                    "index",
                                    "value",
                                    "score",
                                    "wxindex",
                                    "wxIndex",
                                    "indexValue",
                                    "index_value",
                                    "heatValue",
                                    "wxindex_value",
                                    "wxindexValue",
                                    "dayIndex",
                                    "day_index",
                                ],
                            )
                            .or_else(|| {
                                t_opt.and_then(|_| json_u64_any(m, &["num", "y"]))
                            })
                        })
                    });
                let Some(v) = v_opt else { continue };
                if let Some(t) = t_opt {
                    ts.push(t);
                } else {
                    all_have_ts = false;
                }
                vals.push(v);
            }
            if vals.len() >= 2 {
                if vals.len() > 30 {
                    let drop = vals.len() - 30;
                    vals.drain(0..drop);
                    if all_have_ts && ts.len() >= drop {
                        ts.drain(0..drop);
                    }
                }
                if !all_have_ts || ts.len() != vals.len() {
                    ts.clear();
                }
                return (vals, ts);
            }
        }
    }
    (Vec::new(), Vec::new())
}

fn extract_wxindex_rate(
    obj: &serde_json::Map<String, serde_json::Value>,
    series: &[u64],
) -> (Option<String>, Option<i8>) {
    let explicit_sign = obj
        .get("isUp")
        .or_else(|| obj.get("rise"))
        .and_then(|v| v.as_bool())
        .map(|up| if up { 1i8 } else { -1i8 })
        .or_else(|| {
            ["sign", "direction", "changeType"]
                .iter()
                .find_map(|k| obj.get(*k).and_then(|v| v.as_i64()))
                .map(|n| if n > 0 { 1 } else if n < 0 { -1 } else { 0 })
        });
    let rate_keys = [
        "dayRate", "day_rate", "ringRate", "ring_rate", "changeRate", "change_rate",
        "dailyRate", "rateStr", "dayRatio", "day_ratio", "ratio",
    ];
    for k in rate_keys {
        if let Some(val) = obj.get(k) {
            if let Some(s) = val.as_str().map(clean_search_html).filter(|s| !s.is_empty()) {
                let sign = explicit_sign.unwrap_or_else(|| {
                    if s.starts_with('-') || s.contains('▼') {
                        -1
                    } else if s.starts_with('+') || s.contains('▲') {
                        1
                    } else {
                        let num = s.trim_end_matches('%').trim().parse::<f64>().unwrap_or(0.0);
                        if num < 0.0 { -1 } else if num > 0.0 { 1 } else { 0 }
                    }
                });
                return (Some(s), Some(sign));
            }
            if let Some(n) = val.as_f64() {
                let pct = if k.to_ascii_lowercase().contains("ratio") && n.abs() <= 2.0 {
                    n * 100.0
                } else {
                    n
                };
                let sign = explicit_sign.unwrap_or_else(|| {
                    if pct > 0.0 { 1 } else if pct < 0.0 { -1 } else { 0 }
                });
                let formatted = if sign < 0 {
                    format!("-{:.2}%", pct.abs())
                } else if sign > 0 {
                    format!("+{:.2}%", pct.abs())
                } else {
                    "0.00%".into()
                };
                return (Some(formatted), Some(sign));
            }
        }
    }
    if series.len() >= 2 {
        let last = series[series.len() - 1];
        let prev = series[series.len() - 2];
        if last > 0 && prev > 0 {
            let sign = if last > prev { 1 } else if last < prev { -1 } else { 0 };
            let pct = (last.abs_diff(prev) as f64 / prev as f64) * 100.0;
            let formatted = if sign < 0 {
                format!("-{pct:.2}%")
            } else if sign > 0 {
                format!("+{pct:.2}%")
            } else {
                "0.00%".into()
            };
            return (Some(formatted), Some(sign));
        } else if prev == 0 && last > 0 {
            return (Some("+100.00%".into()), Some(1));
        } else if prev == 0 && last == 0 {
            return (Some("0.00%".into()), Some(0));
        } else {
            return (Some("-100.00%".into()), Some(-1));
        }
    }
    (None, None)
}

fn parse_nested_json_obj(val: Option<&serde_json::Value>) -> Option<serde_json::Map<String, serde_json::Value>> {
    let val = val?;
    if let Some(m) = val.as_object() {
        return Some(m.clone());
    }
    if let Some(s) = val.as_str().map(str::trim).filter(|s| s.starts_with('{')) {
        if let Ok(serde_json::Value::Object(m)) = serde_json::from_str::<serde_json::Value>(s) {
            return Some(m);
        }
    }
    None
}

fn extract_nested_weapp_info(
    obj: &serde_json::Map<String, serde_json::Value>,
    extra: Option<&serde_json::Map<String, serde_json::Value>>,
) -> (Option<String>, Option<String>, Option<String>) {
    let mut candidates: Vec<&serde_json::Map<String, serde_json::Value>> = vec![obj];
    if let Some(ex) = extra {
        candidates.push(ex);
    }
    for container_key in ["jumpInfo", "jump_info", "weappInfo", "weapp_info", "weapp", "action", "actionInfo", "boxInfo"] {
        if let Some(m) = obj.get(container_key).and_then(|v| v.as_object()) {
            candidates.push(m);
        }
        if let Some(ex) = extra {
            if let Some(m) = ex.get(container_key).and_then(|v| v.as_object()) {
                candidates.push(m);
            }
        }
    }
    let mut uname = None;
    let mut app_id = None;
    let mut path = None;
    for m in candidates {
        if uname.is_none() {
            uname = json_str_any(m, &["weappUserName", "weapp_username", "weappUsername", "userName", "user_name", "username"])
                .filter(|s| s.ends_with("@app"))
                .map(str::to_owned);
        }
        if app_id.is_none() {
            app_id = json_str_any(m, &["appId", "appid", "weappAppId", "weapp_appid", "app_id"])
                .filter(|s| s.starts_with("wx"))
                .map(str::to_owned);
        }
        if path.is_none() {
            path = json_str_any(m, &["weappPath", "weapp_path", "relativeURL", "relativeUrl", "relative_url", "pagePath", "page_path", "path"])
                .map(str::to_owned);
        }
    }
    (uname, app_id, path)
}

fn json_price_any(obj: &serde_json::Map<String, serde_json::Value>) -> Option<String> {
    for k in ["priceText", "price_text", "showPrice", "show_price", "priceStr", "price_str", "price"] {
        if let Some(v) = obj.get(k) {
            if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                return Some(if s.starts_with('¥') || s.starts_with('$') {
                    s.to_owned()
                } else {
                    format!("¥{s}")
                });
            }
            if let Some(n) = v.as_f64().filter(|n| *n > 0.0) {
                return Some(format!("¥{n:.2}"));
            }
        }
    }
    None
}

fn extract_search_json_depth(
    val: &serde_json::Value,
    category: &str,
    items: &mut Vec<GlobalSearchResultItem>,
    suggestions: &mut Vec<String>,
    related_queries: &mut Vec<String>,
    depth: u8,
) {
    if depth > 18 || (items.len() >= 60 && suggestions.len() >= 20) {
        return;
    }
    match val {
        serde_json::Value::String(s) => {
            let t = s.trim();
            if (t.starts_with('{') || t.starts_with('[')) && t.len() > 2 {
                if let Ok(inner) = serde_json::from_str::<serde_json::Value>(t) {
                    extract_search_json_depth(&inner, category, items, suggestions, related_queries, depth + 1);
                }
            }
        }
        serde_json::Value::Array(arr) => {
            for entry in arr.iter().take(60) {
                extract_search_json_depth(entry, category, items, suggestions, related_queries, depth + 1);
            }
        }
        serde_json::Value::Object(obj) => {
            if let Some(word) = json_str_any(
                obj,
                &["word", "query", "hotword", "hotWord", "searchWord", "wording"],
            ) {
                push_unique_str(suggestions, word.to_owned(), 20);
            }
            if category == "guide" {
                if let Some(text_word) = json_str_any(obj, &["text", "hotwordName"]) {
                    push_unique_str(suggestions, text_word.to_owned(), 20);
                }
            }
            if let Some(rw) = obj.get("relatedWord").and_then(|v| v.as_str()) {
                push_unique_str(related_queries, rw.to_owned(), 16);
            }
            for rkey in ["relatedList", "relatedQueries", "relatedSearch"] {
                if let Some(arr) = obj.get(rkey).and_then(|v| v.as_array()) {
                    for entry in arr {
                        if let Some(s) = entry.as_str() {
                            push_unique_str(related_queries, s.to_owned(), 16);
                        } else if let Some(s) = entry
                            .get("word")
                            .or_else(|| entry.get("query"))
                            .or_else(|| entry.get("title"))
                            .and_then(|v| v.as_str())
                        {
                            push_unique_str(related_queries, s.to_owned(), 16);
                        }
                    }
                }
            }
            let explicit_title = json_str_any(
                obj,
                &[
                    "title", "doc_title", "docTitle", "nick_name", "nickName", "nickname",
                    "app_name", "appName", "songName", "productName",
                ],
            )
            .is_some();
            let title = clean_search_html(
                json_str_any(
                    obj,
                    &[
                        "title", "doc_title", "docTitle", "nickName", "nick_name", "nickname",
                        "app_name", "appName", "songName", "productName", "name",
                    ],
                )
                .unwrap_or(""),
            );
            let url = json_str_any(
                obj,
                &[
                    "docUrl", "doc_url", "jumpUrl", "jump_url", "url", "sourceUrl", "source_url", "link",
                    "webUrl", "web_url", "shareUrl", "share_url", "homepage", "contentUrl", "content_url",
                    "h5Url", "h5_url", "appmsgUrl", "appmsg_url",
                ],
            )
            .unwrap_or("");
            let raw_uname = json_str_any(
                obj,
                &[
                    "userName", "user_name", "username", "bizUserName", "biz_username", "bizUsername",
                    "appUserName", "app_username", "ghId", "gh_id", "weappUsername", "weapp_username",
                ],
            );
            let biz_username = raw_uname.filter(|s| s.starts_with("gh_")).map(str::to_owned);
            let weapp_username = raw_uname
                .filter(|s| s.ends_with("@app"))
                .map(str::to_owned)
                .or_else(|| json_str_any(obj, &["weappUserName", "weapp_username", "weappUsername"]).map(str::to_owned));
            let weapp_app_id = json_str_any(obj, &["appId", "appid", "weappAppId", "weapp_appid", "app_id"])
                .filter(|s| s.starts_with("wx"))
                .map(str::to_owned);
            let weapp_path = json_str_any(obj, &["weappPath", "weapp_path", "pagePath", "page_path", "path"])
                .map(str::to_owned);
            let finder_object_id = json_str_any(obj, &["objectId", "object_id", "feedId", "feed_id"]).map(str::to_owned);
            let finder_nonce_id = json_str_any(obj, &["nonceId", "nonce_id", "objectNonceId", "object_nonce_id"]).map(str::to_owned);
            let finder_username = json_str_any(obj, &["finderUsername", "finder_username", "authorUsername", "author_username"]).map(str::to_owned);
            let listen_id = json_str_any(obj, &["listenId", "listen_id"]).map(str::to_owned);
            let audio_url = non_empty_http_url(
                json_str_any(obj, &["audioUrl", "audio_url", "playUrl", "play_url", "musicUrl", "music_url"]).map(str::to_owned),
            );
            let icon_url = non_empty_http_url(
                json_str_any(
                    obj,
                    &[
                        "iconUrl", "icon_url", "headImgUrl", "head_img_url", "headimgurl", "thumbUrl",
                        "thumb_url", "imgUrl", "img_url", "coverUrl", "cover_url", "picUrl", "pic_url",
                    ],
                )
                .map(str::to_owned),
            );
            let avatar_url = non_empty_http_url(
                json_str_any(obj, &["avatarUrl", "avatar_url", "headImgUrl", "head_img_url", "headimgurl"])
                    .map(str::to_owned),
            );
            let publish_time = json_str_any(obj, &["date", "pubTime", "publishTime", "timeStr", "time_str"])
                .map(str::to_owned);
            let verified_info = json_str_any(obj, &["verifyInfo", "verify_info", "authInfo", "certification"])
                .map(clean_search_html)
                .filter(|s| !s.is_empty());
            let price_text = json_price_any(obj);
            let tag_label = json_str_any(obj, &["tag", "tagText", "tag_text", "categoryName", "label"])
                .map(clean_search_html)
                .filter(|s| !s.is_empty());
            let like_count = json_u32_any(obj, &["likeCount", "like_count", "praiseCount", "diggCount"]);
            let comment_count = json_u32_any(obj, &["commentCount", "comment_count"]);
            let duration_secs = json_u32_any(obj, &["durationSecs", "duration_secs", "videoDuration"]);
            let duration_ms = json_u32_any(obj, &["durationMs", "duration_ms"]);
            let service_type = json_u32_any(obj, &["serviceType", "service_type", "verifyType", "brandFlag"]).unwrap_or(0);
            let is_service_account = matches!(category, "serviceAccounts" | "serviceAccount") || service_type == 2;
            let is_wxindex_cat = matches!(category, "wxindex" | "index" | "wechatindex");
            let wx_source_obj = [
                "source",
                "wxindex",
                "wxindexData",
                "wxindexInfo",
                "wxindex_info",
                "wxindex_data",
                "cardData",
                "cardInfo",
                "extInfo",
                "boxInfo",
                "detail",
                "displayData",
                "indexData",
                "indexInfo",
                "itemInfo",
                "item_info",
                "widgetData",
                "widget_data",
                "content",
                "result",
            ]
            .iter()
            .find_map(|k| parse_nested_json_obj(obj.get(*k)))
            .or_else(|| parse_nested_json_obj(obj.get("data")));
            let has_search_children = ["items", "docList", "resultList", "docs"]
                .iter()
                .any(|k| obj.get(*k).and_then(|v| v.as_array()).is_some())
                || obj
                    .get("data")
                    .and_then(|v| v.as_array())
                    .is_some_and(|arr| {
                        arr.iter()
                            .filter_map(|e| e.as_object())
                            .any(is_search_container_element)
                    });
            let (mut index_series, mut index_timestamps) = wx_source_obj
                .as_ref()
                .map(extract_wxindex_points)
                .unwrap_or_default();
            if index_series.is_empty() && !has_search_children {
                let (s2, t2) = extract_wxindex_points(obj);
                index_series = s2;
                index_timestamps = t2;
            }
            let index_value_keys_with_score = [
                "index", "indexValue", "index_value", "wxIndex", "wx_index",
                "heatValue", "score", "dayIndex", "day_index", "curIndex", "latestIndex",
            ];
            let index_value_keys_strict = [
                "index", "indexValue", "index_value", "wxIndex", "wx_index",
                "heatValue", "dayIndex", "day_index", "curIndex", "latestIndex",
            ];
            let index_value = wx_source_obj
                .as_ref()
                .and_then(|m| json_u64_any(m, &index_value_keys_with_score))
                .or_else(|| {
                    if !has_search_children {
                        json_u64_any(obj, &index_value_keys_strict)
                    } else {
                        None
                    }
                })
                .or_else(|| index_series.last().copied());
            let index_date_keys = ["dateStr", "dateLabel", "indexDate", "updateDate"];
            let index_date_label = wx_source_obj
                .as_ref()
                .and_then(|m| json_str_any(m, &index_date_keys))
                .or_else(|| json_str_any(obj, &index_date_keys))
                .map(clean_search_html)
                .filter(|s| !s.is_empty())
                .or_else(|| index_timestamps.last().copied().and_then(format_wxindex_date_label_cn));
            let (index_day_rate, index_rate_sign) = {
                let r1 = wx_source_obj
                    .as_ref()
                    .map(|m| extract_wxindex_rate(m, &index_series))
                    .unwrap_or((None, None));
                if r1.0.is_some() {
                    r1
                } else {
                    extract_wxindex_rate(obj, &index_series)
                }
            };
            let is_wxindex_card = (index_value.is_some() || !index_series.is_empty())
                && (!has_search_children || wx_source_obj.is_some());
            if is_wxindex_cat && !is_wxindex_card {
                for (_, child) in obj.iter() {
                    match child {
                        serde_json::Value::Object(_) | serde_json::Value::Array(_) | serde_json::Value::String(_) => {
                            extract_search_json_depth(child, category, items, suggestions, related_queries, depth + 1);
                        }
                        _ => {}
                    }
                }
                return;
            }
            if is_wxindex_card {
                let wx_title = if !title.is_empty() {
                    title.clone()
                } else {
                    wx_source_obj
                        .as_ref()
                        .and_then(|m| json_str_any(m, &["title", "query", "word", "keyword"]))
                        .or_else(|| json_str_any(obj, &["query", "word", "keyword"]))
                        .map(clean_search_html)
                        .unwrap_or_else(|| "微信指数".into())
                };
                let (nest_uname, nest_appid, nest_path) =
                    extract_nested_weapp_info(obj, wx_source_obj.as_ref());
                push_unique_search_item(items, GlobalSearchResultItem {
                    title: wx_title,
                    summary: clean_search_html(
                        json_str_any(obj, &["summary", "digest", "desc", "description"]).unwrap_or(""),
                    ),
                    url: url.to_owned(),
                    source: "微信指数".into(),
                    category: category.to_owned(),
                    biz_username: None,
                    icon_url,
                    item_type: Some("wxindex".into()),
                    weapp_username: weapp_username.or(nest_uname).or_else(|| Some("gh_935b85261f35@app".into())),
                    weapp_path: weapp_path.or(nest_path),
                    publish_time,
                    weapp_app_id: weapp_app_id.or(nest_appid).or_else(|| Some("wxc026e7662ec26a3a".into())),
                    index_value,
                    index_day_rate,
                    index_series,
                    index_timestamps,
                    index_date_label,
                    index_rate_sign,
                    ..Default::default()
                });
                return;
            }
            let sns_feed_id = json_str_any(obj, &["snsFeedId", "snsId", "feedId", "objectId"])
                .filter(|_| matches!(category, "moments" | "sns" | "timeline"))
                .map(str::to_owned);
            let sns_publisher = json_str_any(obj, &["publishUsername", "username", "userName", "author"])
                .filter(|_| matches!(category, "moments" | "sns" | "timeline"))
                .map(str::to_owned);
            let sns_create_time = if matches!(category, "moments" | "sns" | "timeline") {
                json_u32_any(obj, &["createTime", "create_time", "publishTime", "timestamp"])
            } else {
                None
            };
            let is_moment_candidate = matches!(category, "moments" | "sns" | "timeline")
                && biz_username.is_none()
                && weapp_username.is_none()
                && weapp_app_id.is_none()
                && listen_id.is_none()
                && !url.contains("mp.weixin.qq.com")
                && (sns_feed_id.is_some()
                    || json_str_any(obj, &["contentDesc", "snsContent", "timelineXml", "rawXml"]).is_some()
                    || (sns_publisher.is_some() && sns_create_time.is_some()));
            if matches!(category, "moments" | "sns" | "timeline") && !is_moment_candidate {
                for (_, child) in obj.iter() {
                    match child {
                        serde_json::Value::Object(_) | serde_json::Value::Array(_) | serde_json::Value::String(_) => {
                            extract_search_json_depth(child, category, items, suggestions, related_queries, depth + 1);
                        }
                        _ => {}
                    }
                }
                return;
            }
            if category == "guide"
                && !title.is_empty()
                && url.is_empty()
                && biz_username.is_none()
                && weapp_username.is_none()
                && weapp_app_id.is_none()
            {
                push_unique_str(suggestions, title.clone(), 20);
            }
            let summary_text = clean_search_html(
                json_str_any(obj, &["summary", "digest", "desc", "description", "signature", "abstract", "answer"])
                    .unwrap_or(""),
            );
            if !title.is_empty()
                && (!url.is_empty()
                    || biz_username.is_some()
                    || weapp_username.is_some()
                    || weapp_app_id.is_some()
                    || finder_object_id.is_some()
                    || listen_id.is_some()
                    || index_value.is_some()
                    || sns_feed_id.is_some()
                    || (explicit_title && !summary_text.is_empty() && category != "guide"))
            {
                let summary = summary_text.clone();
                let source_raw = json_str_any(
                    obj,
                    &["source", "verifyInfo", "verify_info", "userName", "user_name", "author", "nick_name", "shopName"],
                )
                .unwrap_or("微信搜索");
                let source = clean_search_html(source_raw);
                let item_type = infer_search_item_type(
                    category,
                    url,
                    biz_username.as_deref(),
                    weapp_username.as_deref(),
                    weapp_app_id.as_deref(),
                    finder_object_id.as_deref(),
                    listen_id.as_deref(),
                    is_service_account,
                );
                push_unique_search_item(items, GlobalSearchResultItem {
                    title,
                    summary,
                    url: url.to_owned(),
                    source: if source.is_empty() { "微信搜索".into() } else { source },
                    category: category.to_owned(),
                    biz_username,
                    icon_url,
                    item_type: Some(item_type.into()),
                    weapp_username,
                    weapp_path,
                    publish_time,
                    weapp_app_id,
                    finder_object_id,
                    finder_nonce_id,
                    finder_username,
                    finder_decode_key: None,
                    avatar_url,
                    duration_secs,
                    like_count,
                    comment_count,
                    listen_id,
                    audio_url,
                    duration_ms,
                    verified_info,
                    price_text,
                    tag_label,
                    is_service_account: if is_service_account { Some(true) } else { None },
                    sns_feed_id,
                    sns_publisher,
                    sns_create_time,
                    index_value,
                    index_day_rate,
                    index_series,
                    index_timestamps,
                    index_date_label,
                    index_rate_sign,
                });
            }
            for (_, child) in obj.iter() {
                match child {
                    serde_json::Value::Object(_) | serde_json::Value::Array(_) | serde_json::Value::String(_) => {
                        extract_search_json_depth(child, category, items, suggestions, related_queries, depth + 1);
                    }
                    _ => {}
                }
            }
        }
        _ => {}
    }
}

struct H5AuthResult {
    token: Vec<u8>,
    routes: Vec<(String, u16, String)>,
    use_ios: bool,
}

fn inject_base_request_json(state: &AccountState, ios: bool, req_json: &str) -> String {
    let Ok(mut val) = serde_json::from_str::<serde_json::Value>(req_json) else {
        return req_json.to_owned();
    };
    let Some(obj) = val.as_object_mut() else {
        return req_json.to_owned();
    };
    let cv = if ios { IOS_CLIENT_VERSION } else { state.device.client_version as u32 };
    let session_key_str = String::from_utf8_lossy(&state.session_key).into_owned();
    let device_id_str = String::from_utf8_lossy(&state.device.device_id).into_owned();
    obj.insert(
        "BaseRequest".to_owned(),
        serde_json::json!({
            "SessionKey": session_key_str,
            "Uin": state.uin,
            "DeviceID": device_id_str,
            "ClientVersion": cv,
            "DeviceType": "",
            "Scene": 0,
        }),
    );
    val.to_string()
}

fn decode_h5_auth_with_routes(raw: &[u8], use_ios: bool) -> Result<H5AuthResult> {
    let fields = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &fields)?;
    let token = opt_bytes(&fields, 2)?
        .filter(|b| !b.is_empty() && b.len() <= 8192)
        .ok_or_else(|| anyhow::anyhow!("h5auth_ticket_missing"))?
        .to_vec();
    let mut routes = Vec::new();
    let mut push_route = |entry_raw: &[u8]| {
        if let Ok(ef) = p::decode(entry_raw) {
            let scope = opt_str(&ef, 1).ok().flatten().unwrap_or_default();
            let cgi_id = opt_u64(&ef, 2).ok().flatten().unwrap_or(0) as u16;
            let cgi_url = opt_str(&ef, 3).ok().flatten().unwrap_or_default();
            if !scope.is_empty() && cgi_id != 0 && !cgi_url.is_empty() {
                routes.push((scope, cgi_id, cgi_url));
            }
        }
    };
    for raw_entry in repeated_bytes(&fields, 5) {
        if let Ok(list_fields) = p::decode(raw_entry) {
            for item in repeated_bytes(&list_fields, 1) {
                push_route(item);
            }
        }
        push_route(raw_entry);
    }
    Ok(H5AuthResult { token, routes, use_ios })
}

async fn h5_ext_transfer_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    scope: &str,
    h5_url: &str,
    target_cgi_id: u32,
    target_route: &str,
    req_json: &str,
    before_submit: &F,
) -> Result<String> {
    let auth = match rpc
        .call_cgi_guarded(
            |state| Ok((H5_AUTH_CGI, Cow::Borrowed(H5_AUTH_PATH), h5_auth_body(&base_req_for(state, false)?)?)),
            |_, raw| decode_h5_auth_with_routes(raw, false),
            before_submit,
        )
        .await
    {
        Ok(res) => res,
        Err(err)
            if ExtensionServiceRejected::find(&err).is_some()
                && !wechat_ext_rpc::is_session_rejected_any(&err) =>
        {
            rpc.call_cgi_guarded_with_client_version(
                Some(IOS_CLIENT_VERSION),
                |state| Ok((H5_AUTH_CGI, Cow::Borrowed(H5_AUTH_PATH), h5_auth_body(&base_req_for(state, true)?)?)),
                |_, raw| decode_h5_auth_with_routes(raw, true),
                before_submit,
            )
            .await?
        }
        Err(err) => return Err(err),
    };

    let (cgi_id, cgi_path) = auth
        .routes
        .iter()
        .find(|(s, _, _)| s == scope)
        .map(|(_, id, path)| (*id, path.clone()))
        .unwrap_or((H5_EXT_TRANSFER_CGI, H5_EXT_TRANSFER_PATH.to_owned()));

    for (control_byte, inject_base) in [
        (H5_TRANSFER_CONTROL_DEFAULT, false),
        (0u64, false),
        (0u64, true),
    ] {
        let token = auth.token.clone();
        let scope_s = scope.to_owned();
        let url_s = h5_url.to_owned();
        let route_s = target_route.to_owned();
        let json_s = req_json.to_owned();
        let path_s = cgi_path.clone();
        let use_ios = auth.use_ios;
        let cv = use_ios.then_some(IOS_CLIENT_VERSION);
        let attempt = rpc
            .call_cgi_guarded_with_client_version(
                cv,
                move |state| {
                    let final_json = if inject_base {
                        Cow::Owned(inject_base_request_json(state, use_ios, &json_s))
                    } else {
                        Cow::Borrowed(json_s.as_str())
                    };
                    let inner = p::message(&[
                        p::bytes(1, route_s.as_bytes()),
                        p::bytes(2, final_json.as_bytes()),
                        p::uint(3, u64::from(target_cgi_id)),
                    ])?;
                    let body = p::message(&[
                        p::bytes(1, &base_req_for(state, use_ios)?),
                        p::bytes(2, &inner),
                        p::bytes(3, &token),
                        p::bytes(5, url_s.as_bytes()),
                        p::uint(6, control_byte),
                        p::bytes(7, scope_s.as_bytes()),
                        p::uint(10, 0),
                    ])?;
                    Ok((cgi_id, Cow::Owned(path_s), body))
                },
                |_, raw| -> Result<(i32, String, String)> {
                    let fields = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &fields)?;
                    let inner = opt_bytes(&fields, 2)?
                        .ok_or_else(|| anyhow::anyhow!("h5exttransfer_inner_missing"))?;
                    let inf = p::decode(inner)?;
                    let ret = opt_i32(&inf, 1)?.unwrap_or(0);
                    let msg = opt_str(&inf, 2)?.unwrap_or_default();
                    let resp_json = opt_str(&inf, 3)?.unwrap_or_default();
                    Ok((ret, msg, resp_json))
                },
                before_submit,
            )
            .await;

        if let Ok((ret, msg, resp_json)) = attempt {
            if ret == 0 && !resp_json.trim().is_empty() {
                return Ok(resp_json);
            }
            if control_byte == 0 && inject_base && ret != 0 {
                let err = anyhow::Error::new(ExtensionServiceRejected::new(ExtensionService::Ecosystem, ret));
                return Err(if msg.is_empty() { err } else { err.context(msg) });
            }
        }
    }
    Err(anyhow::anyhow!("h5exttransfer_empty_response"))
}

pub fn decode_search_contact_resp(raw: &[u8]) -> Result<Vec<GlobalSearchResultItem>> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "search_contact_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    let push_entry = |items: &mut Vec<GlobalSearchResultItem>,
                      uname: String,
                      nick: String,
                      sig: String,
                      verify: String,
                      icon: Option<String>,
                      verify_flag: u32| {
        if uname.is_empty() && nick.is_empty() {
            return;
        }
        let clean_nick = clean_search_html(&nick);
        let clean_sig = clean_search_html(&sig);
        let clean_verify = clean_search_html(&verify);
        let title = if !clean_nick.is_empty() { clean_nick } else { uname.clone() };
        let biz = if uname.starts_with("gh_") || (verify_flag & 0x8) != 0 {
            Some(uname.clone())
        } else {
            None
        };
        let source = if !clean_verify.is_empty() {
            clean_verify.clone()
        } else if biz.is_some() {
            "服务号 / 公众号".to_owned()
        } else {
            uname.clone()
        };
        if !items.iter().any(|it| it.title == title && it.biz_username == biz) {
            items.push(GlobalSearchResultItem {
                title,
                summary: clean_sig,
                url: String::new(),
                source,
                category: "officialAccounts".to_owned(),
                biz_username: biz,
                icon_url: non_empty_http_url(icon),
                item_type: Some("biz".into()),
                verified_info: if !clean_verify.is_empty() { Some(clean_verify) } else { None },
                ..Default::default()
            });
        }
    };

    let top_user = opt_bytes(&f, 2)?.and_then(decode_sk_or_utf8).unwrap_or_default();
    let top_nick = opt_bytes(&f, 3)?.and_then(decode_sk_or_utf8).unwrap_or_default();
    let top_sig = opt_str(&f, 10)?.unwrap_or_default();
    let top_vflag = opt_u32(&f, 12)?.unwrap_or(0);
    let top_verify = opt_str(&f, 13)?.unwrap_or_default();
    let top_icon = opt_str(&f, 28)?.or(opt_str(&f, 27)?);
    push_entry(&mut items, top_user, top_nick, top_sig, top_verify, top_icon, top_vflag);

    for entry in repeated_bytes(&f, 26) {
        if let Ok(cf) = p::decode(entry) {
            let uname = opt_bytes(&cf, 1)?.and_then(decode_sk_or_utf8).unwrap_or_default();
            let nick = opt_bytes(&cf, 2)?.and_then(decode_sk_or_utf8).unwrap_or_default();
            let sig = opt_str(&cf, 9)?.unwrap_or_default();
            let vflag = opt_u32(&cf, 11)?.unwrap_or(0);
            let verify = opt_str(&cf, 12)?.unwrap_or_default();
            let icon = opt_str(&cf, 21)?.or(opt_str(&cf, 20)?);
            push_entry(&mut items, uname, nick, sig, verify, icon, vflag);
        }
    }
    Ok(items)
}

/// Dedicated search for Official / Service accounts (`gh_*`): direct SearchContact exact matches
/// merged with the `officialAccounts` web search.
pub async fn search_biz_accounts_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    query: &str,
    offset: u32,
    before_submit: F,
) -> Result<WebSearchReply> {
    let q = query.trim().to_owned();
    ensure!(!q.is_empty() && q.len() <= 128, "invalid_biz_search_query");
    let mut merged = WebSearchReply {
        items: Vec::new(),
        suggestions: Vec::new(),
        related_queries: Vec::new(),
        next_offset: offset,
        has_more: false,
        ..Default::default()
    };
    if offset == 0 {
        let q_c = q.clone();
        if let Ok(found) = call_cgi_ios_first(
            rpc,
            move |state, ios| {
                let req = p::message(&[
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::bytes(2, &sk_string(&q_c)?),
                    p::uint(3, 1),
                    p::uint(5, 1),
                    p::uint(6, 2),
                ])?;
                Ok((SEARCH_CONTACT_CGI, Cow::Borrowed(SEARCH_CONTACT_PATH), req))
            },
            |_, raw| decode_search_contact_resp(raw),
            &before_submit,
        )
        .await
        {
            for item in found {
                if item.biz_username.is_some() {
                    push_unique_search_item(&mut merged.items, item);
                }
            }
        }
    }
    if let Ok(web) =
        global_web_search_paged_guarded(rpc, &q, "officialAccounts", offset, &before_submit).await
    {
        for item in web.items {
            if item.biz_username.is_some() || item.item_type.as_deref() == Some("biz") {
                push_unique_search_item(&mut merged.items, item);
            }
        }
        merged.related_queries = web.related_queries;
        merged.next_offset = web.next_offset;
        merged.has_more = web.has_more;
    }
    Ok(merged)
}

fn merge_web_search_reply(dst: &mut WebSearchReply, src: WebSearchReply) {
    for item in src.items {
        push_unique_search_item(&mut dst.items, item);
    }
    if dst.session_buffer_base64.is_none() {
        dst.session_buffer_base64 = src.session_buffer_base64;
    }
    for s in src.suggestions {
        push_unique_str(&mut dst.suggestions, s, 20);
    }
    for r in src.related_queries {
        push_unique_str(&mut dst.related_queries, r, 16);
    }
    if src.next_offset > dst.next_offset {
        dst.next_offset = src.next_offset;
    }
    if src.has_more {
        dst.has_more = true;
    }
}

pub fn encode_sns_search_object_request(
    base_req: &[u8],
    query: &str,
    cursor: &str,
    filter: &str,
) -> Result<Vec<u8>> {
    // WeChat 8.0.81 aff::SnsSearchObjectRequest (CGI 9825):
    // 1 = BaseRequest, 2 = query, 3 = cursor/context, 4 = filter
    let mut fields = vec![
        p::bytes(1, base_req),
        p::bytes(2, query.as_bytes()),
    ];
    if !cursor.is_empty() {
        fields.push(p::bytes(3, cursor.as_bytes()));
    }
    if !filter.is_empty() {
        fields.push(p::bytes(4, filter.as_bytes()));
    }
    p::message(&fields)
}

pub fn decode_sns_search_object_response(raw: &[u8]) -> Result<WebSearchReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "sns_search_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    for item_raw in repeated_bytes(&f, 2) {
        let Ok(rf) = p::decode(item_raw) else { continue };
        let Some(obj_raw) = opt_bytes(&rf, 1).ok().flatten() else { continue };
        let Ok(of) = p::decode(obj_raw) else { continue };
        let obj_id = opt_u64(&of, 1).ok().flatten().unwrap_or(0);
        let username = opt_str(&of, 2).ok().flatten().unwrap_or_default();
        let nickname = opt_str(&of, 3).ok().flatten().unwrap_or_default();
        let create_time = opt_u32(&of, 4).ok().flatten().unwrap_or(0);
        let item_highlight = opt_str(&rf, 5)
            .ok()
            .flatten()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                repeated_bytes(&rf, 3)
                    .into_iter()
                    .chain(repeated_bytes(&rf, 4))
                    .filter_map(|b| std::str::from_utf8(b).ok())
                    .map(|s| s.trim().to_owned())
                    .find(|s| !s.is_empty())
            })
            .unwrap_or_default();
        let xml_bytes = opt_bytes(&of, 5)
            .ok()
            .flatten()
            .and_then(|env| p::decode(env).ok())
            .and_then(|ef| opt_bytes(&ef, 2).ok().flatten().map(|b| b.to_vec()))
            .or_else(|| opt_bytes(&of, 5).ok().flatten().map(|b| b.to_vec()))
            .unwrap_or_default();
        let xml_str = String::from_utf8_lossy(&xml_bytes);
        let mut content_desc = String::new();
        let mut share_title = String::new();
        let mut content_url = String::new();
        let mut thumb_url: Option<String> = None;
        if let Ok(doc) = roxmltree::Document::parse(&xml_str) {
            content_desc = doc
                .descendants()
                .find(|n| n.has_tag_name("contentDesc"))
                .and_then(|n| n.text())
                .map(str::trim)
                .unwrap_or("")
                .to_owned();
            if let Some(co) = doc.descendants().find(|n| n.has_tag_name("contentObject") || n.has_tag_name("ContentObject")) {
                share_title = co
                    .descendants()
                    .find(|n| n.has_tag_name("title") || n.has_tag_name("description"))
                    .and_then(|n| n.text())
                    .map(str::trim)
                    .unwrap_or("")
                    .to_owned();
                content_url = co
                    .descendants()
                    .find(|n| n.has_tag_name("contentUrl"))
                    .and_then(|n| n.text())
                    .map(str::trim)
                    .unwrap_or("")
                    .to_owned();
                thumb_url = non_empty_http_url(
                    co.descendants()
                        .find(|n| n.has_tag_name("thumb") || n.has_tag_name("Thumb"))
                        .and_then(|n| n.text())
                        .map(|s| s.trim().to_owned()),
                )
                .or_else(|| {
                    co.descendants()
                        .filter(|n| n.has_tag_name("media") || n.has_tag_name("Media"))
                        .find_map(|m| {
                            m.descendants()
                                .find(|n| n.has_tag_name("thumb") || n.has_tag_name("url"))
                                .and_then(|n| n.text())
                                .and_then(|s| non_empty_http_url(Some(s.trim().to_owned())))
                        })
                });
            }
        }
        let clean_content = clean_search_html(&content_desc);
        let clean_share = clean_search_html(&share_title);
        let clean_highlight = clean_search_html(&item_highlight);
        let display_author = if !nickname.trim().is_empty() {
            nickname.trim().to_owned()
        } else {
            username.clone()
        };
        let title = if !clean_content.is_empty() {
            clean_content.clone()
        } else if !clean_share.is_empty() {
            clean_share.clone()
        } else if !clean_highlight.is_empty() {
            clean_highlight.clone()
        } else {
            format!("{display_author} 的朋友圈")
        };
        let summary = if !clean_share.is_empty() && clean_share != title {
            clean_share
        } else if !clean_highlight.is_empty() && clean_highlight != title {
            clean_highlight
        } else if !display_author.is_empty() {
            format!("来自 {display_author} 的朋友圈")
        } else {
            String::new()
        };
        if obj_id == 0 && title.is_empty() {
            continue;
        }
        let sns_feed_id = if obj_id != 0 { Some(obj_id.to_string()) } else { None };
        let sns_publisher = if !username.is_empty() { Some(username) } else { None };
        push_unique_search_item(
            &mut items,
            GlobalSearchResultItem {
                title,
                summary,
                url: content_url,
                source: if display_author.is_empty() { "朋友圈".into() } else { display_author },
                category: "moments".into(),
                icon_url: thumb_url,
                item_type: Some("moments".into()),
                sns_feed_id,
                sns_publisher,
                sns_create_time: (create_time > 0).then_some(create_time),
                ..Default::default()
            },
        );
    }
    let next_cursor = opt_str(&f, 3).ok().flatten().filter(|s| !s.is_empty());
    let has_more = opt_u32(&f, 5).ok().flatten().unwrap_or(0) != 0 || next_cursor.is_some();
    Ok(WebSearchReply {
        items,
        suggestions: Vec::new(),
        related_queries: Vec::new(),
        next_offset: 0,
        has_more,
        session_buffer_base64: next_cursor,
    })
}

pub async fn global_web_search_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    query: &str,
    category: &str,
    before_submit: F,
) -> Result<WebSearchReply> {
    global_web_search_paged_guarded(rpc, query, category, 0, before_submit).await
}

async fn try_web_search_routes<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    routes: &[(u16, &'static str, u32, u64)],
    query: &str,
    cat: &str,
    offset: u32,
    search_id: &str,
    session_id: &str,
    extra_kv: &[(&str, &str)],
    merged: &mut WebSearchReply,
    last_err: &mut Option<anyhow::Error>,
    before_submit: &F,
) -> bool {
    let kv_owned: Vec<(String, String)> = extra_kv
        .iter()
        .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
        .collect();
    for &(cgi, path, scene, btype) in routes {
        let cat_copy = cat.to_owned();
        let q_copy = query.to_owned();
        let sid_copy = search_id.to_owned();
        let sess_copy = session_id.to_owned();
        let kvs = kv_owned.clone();
        match call_cgi_ios_first(
            rpc,
            move |_, _| {
                let pairs: Vec<(&str, &str)> =
                    kvs.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
                Ok((
                    cgi,
                    Cow::Borrowed(path),
                    encode_web_search_request_with_ext(
                        &q_copy, btype, scene, offset, &sid_copy, &sess_copy, &pairs,
                    )?,
                ))
            },
            move |_, raw| decode_search_json_or_pb(raw, &cat_copy),
            before_submit,
        )
        .await
        {
            Ok(reply) => {
                let got_items = !reply.items.is_empty();
                merge_web_search_reply(merged, reply);
                if got_items {
                    if merged.next_offset == 0 {
                        merged.next_offset = offset.saturating_add(10);
                    }
                    return true;
                }
            }
            Err(e) => *last_err = Some(e),
        }
    }
    false
}

pub async fn global_web_search_paged_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    query: &str,
    category: &str,
    offset: u32,
    before_submit: F,
) -> Result<WebSearchReply> {
    global_web_search_ext_guarded(rpc, query, category, offset, None, None, before_submit).await
}

pub async fn global_web_search_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    query: &str,
    category: &str,
    offset: u32,
    cursor: Option<&str>,
    filter: Option<&str>,
    before_submit: F,
) -> Result<WebSearchReply> {
    let q = query.trim().to_owned();
    let raw_cat = category.trim().to_owned();
    let (is_suggest, cat) = if let Some(scope) = raw_cat.strip_prefix("suggest:") {
        let s = scope.trim();
        (true, if s.is_empty() { "all".to_owned() } else { s.to_owned() })
    } else if raw_cat == "suggest" {
        (true, "all".to_owned())
    } else {
        (false, raw_cat)
    };
    let ts = wechat_protocol::wire::unix_time().unwrap_or(0);
    let search_id = format!("lt-{ts}-{}", q.len());
    let session_id = format!("lts-{ts}");
    let request_id = format!("ltr-{ts}-{offset}");

    let business_type = search_business_type_for_category(&cat);

    if cat == "guide" {
        let mut guide_reply = WebSearchReply::default();
        for (scene, req_type) in [(20u32, 0u32), (20u32, 1u32), (3u32, 0u32)] {
            if let Ok(reply) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    Ok((
                        SEARCH_GUIDE_CGI,
                        Cow::Borrowed(SEARCH_GUIDE_PATH),
                        encode_search_guide_request_with_type(0, scene, req_type)?,
                    ))
                },
                |_, raw| decode_search_json_or_pb(raw, "guide"),
                &before_submit,
            )
            .await
            {
                merge_web_search_reply(&mut guide_reply, reply);
                if guide_reply.suggestions.len() >= 8 {
                    break;
                }
            }
        }
        if guide_reply.suggestions.len() < 6 {
            if let Ok(cfg_reply) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    Ok((
                        WEB_SEARCH_CONFIG_CGI,
                        Cow::Borrowed(WEB_SEARCH_CONFIG_PATH),
                        encode_web_search_config_request(20, 0)?,
                    ))
                },
                |_, raw| decode_search_json_or_pb(raw, "guide"),
                &before_submit,
            )
            .await
            {
                merge_web_search_reply(&mut guide_reply, cfg_reply);
            }
        }
        return Ok(guide_reply);
    }

    ensure!(!q.is_empty() && q.len() <= 256, "invalid_search_query");

    if is_suggest {
        let mut merged = WebSearchReply::default();
        let q_p = q.clone();
        let sess_p = session_id.clone();
        let req_p = request_id.clone();
        let cat_p = cat.clone();
        if let Ok(pardus) = call_cgi_ios_first(
            rpc,
            move |_, _| {
                Ok((
                    PARDUS_SEARCH_CGI,
                    Cow::Borrowed(PARDUS_SEARCH_PATH),
                    encode_pardus_search_request(&q_p, business_type, 3, &sess_p, &req_p)?,
                ))
            },
            move |_, raw| decode_pardus_search_resp(raw, &cat_p),
            &before_submit,
        )
        .await
        {
            merge_web_search_reply(&mut merged, pardus);
        }
        for scene in [20u32, 3u32] {
            let q_s = q.clone();
            let sid_s = search_id.clone();
            let sess_s = session_id.clone();
            if let Ok(sug) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    Ok((
                        SEARCH_SUGGEST_CGI,
                        Cow::Borrowed(SEARCH_SUGGEST_PATH),
                        encode_web_search_request_with_offset(&q_s, business_type, scene, 0, &sid_s, &sess_s)?,
                    ))
                },
                |_, raw| decode_search_json_or_pb(raw, "suggest"),
                &before_submit,
            )
            .await
            {
                merge_web_search_reply(&mut merged, sug);
                if !merged.suggestions.is_empty() {
                    break;
                }
            }
        }
        return Ok(merged);
    }

    if matches!(cat.as_str(), "channels" | "finder" | "video") {
        if let Ok(finder_reply) = finder_action_guarded(rpc, "search", Some(&q), None, None, None, None, offset, &before_submit).await {
            let items: Vec<GlobalSearchResultItem> = finder_reply
                .feeds
                .into_iter()
                .filter_map(|feed| {
                    let cover = feed.cover_url.clone();
                    let media = feed.media_url.clone();
                    let url = media.or_else(|| cover.clone()).unwrap_or_default();
                    let clean_desc = clean_search_html(&feed.description);
                    let clean_nick = clean_search_html(&feed.nickname);
                    let title = if !clean_desc.is_empty() {
                        clean_desc
                    } else {
                        clean_nick.clone()
                    };
                    if title.is_empty() && feed.object_id.is_empty() && url.is_empty() {
                        return None;
                    }
                    let summary = if clean_nick.is_empty() {
                        format!("点赞 {} · 评论 {}", feed.like_count, feed.comment_count)
                    } else {
                        format!("{} · 点赞 {} · 评论 {}", clean_nick, feed.like_count, feed.comment_count)
                    };
                    Some(GlobalSearchResultItem {
                        title,
                        summary,
                        url,
                        source: if clean_nick.is_empty() { "微信视频号".into() } else { clean_nick },
                        category: cat.clone(),
                        icon_url: cover,
                        item_type: Some("channel".into()),
                        finder_object_id: if feed.object_id.is_empty() { None } else { Some(feed.object_id) },
                        finder_nonce_id: if feed.nonce_id.is_empty() { None } else { Some(feed.nonce_id) },
                        finder_username: if feed.username.is_empty() { None } else { Some(feed.username) },
                        finder_decode_key: feed.decode_key,
                        avatar_url: feed.avatar_url,
                        duration_secs: if feed.duration_secs > 0 { Some(feed.duration_secs) } else { None },
                        like_count: Some(feed.like_count),
                        comment_count: Some(feed.comment_count),
                        ..Default::default()
                    })
                })
                .collect();
            if !items.is_empty() {
                return Ok(WebSearchReply {
                    items,
                    next_offset: finder_reply.offset,
                    has_more: finder_reply.has_more,
                    ..Default::default()
                });
            }
        }
    }

    if matches!(cat.as_str(), "sticker" | "emoji") && offset == 0 {
        if let Ok(reply) = crate::cat1_ext::emoji_store_action_guarded(rpc, "recommend", Some(&q), None, 0, None, None, &before_submit).await {
            let items: Vec<GlobalSearchResultItem> = reply
                .items
                .into_iter()
                .filter_map(|e| {
                    let url = e.url.clone().or_else(|| e.thumb_url.clone()).unwrap_or_default();
                    if url.is_empty() {
                        return None;
                    }
                    Some(GlobalSearchResultItem {
                        title: if e.meaning.is_empty() { q.clone() } else { e.meaning.clone() },
                        summary: e.meaning,
                        url,
                        source: "表情".into(),
                        category: cat.clone(),
                        icon_url: e.thumb_url,
                        item_type: Some("sticker".into()),
                        ..Default::default()
                    })
                })
                .collect();
            if !items.is_empty() {
                return Ok(WebSearchReply {
                    items,
                    ..Default::default()
                });
            }
        }
    }

    if matches!(cat.as_str(), "music" | "audio" | "ting") && offset == 0 {
        let is_audio = matches!(cat.as_str(), "audio" | "ting");
        let stype = if is_audio { 0 } else { 2 };
        if let Ok(ting_reply) = ting_action_guarded(
            rpc,
            TingActionInput {
                op: "search",
                listen_id: None,
                category_id: None,
                query: Some(&q),
                search_type: Some(stype),
                session_buffer_base64: None,
                cancel_like: false,
                ..Default::default()
            },
            &before_submit,
        )
        .await
        {
            let items: Vec<GlobalSearchResultItem> = ting_reply
                .tracks
                .into_iter()
                .filter_map(|t| {
                    let web_url = t.web_url.clone().unwrap_or_default();
                    let audio_url = t.audio_url.clone();
                    let listen_id = if t.listen_id.trim().is_empty() { None } else { Some(t.listen_id.clone()) };
                    if t.title.is_empty() || (audio_url.is_none() && listen_id.is_none() && web_url.is_empty()) {
                        return None;
                    }
                    let url = audio_url.clone().unwrap_or(web_url);
                    Some(GlobalSearchResultItem {
                        title: t.title,
                        summary: if t.source_desc.as_deref().unwrap_or("").is_empty() {
                            t.author.clone()
                        } else {
                            format!("{} · {}", t.author, t.source_desc.unwrap_or_default())
                        },
                        url,
                        source: if t.author.is_empty() {
                            if is_audio { "微信听一听".into() } else { "听一听音乐".into() }
                        } else {
                            t.author
                        },
                        category: cat.clone(),
                        icon_url: t.cover_url,
                        item_type: Some(if is_audio { "audio" } else { "music" }.into()),
                        listen_id,
                        audio_url,
                        duration_ms: if t.duration_ms > 0 { Some(t.duration_ms) } else { None },
                        tag_label: Some(if is_audio { "音频".into() } else { "音乐".into() }),
                        ..Default::default()
                    })
                })
                .collect();
            if !items.is_empty() {
                return Ok(WebSearchReply {
                    items,
                    ..Default::default()
                });
            }
        }
    }

    let mut merged = WebSearchReply::default();
    let mut last_err: Option<anyhow::Error> = None;

    // 0. Moments search (`mmsnssearchobject`, CGI 9825) when searching 朋友圈.
    // Self-contained early return: NEVER fall through to PardusSearch (CGI 1076) or business_type=0!
    let cursor_str = cursor.unwrap_or("").trim().to_owned();
    let raw_filter = filter.unwrap_or("").trim();
    let filter_str = if raw_filter.starts_with('{') { "" } else { raw_filter }.to_owned();
    if matches!(cat.as_str(), "moments" | "sns" | "timeline") {
        if offset == 0 || !cursor_str.is_empty() {
            let q_sns = q.clone();
            let c_sns = cursor_str.clone();
            let f_sns = filter_str.clone();
            match call_cgi_with_ios_fallback(
                rpc,
                move |state, ios| {
                    let req = encode_sns_search_object_request(&base_req_for(state, ios)?, &q_sns, &c_sns, &f_sns)?;
                    Ok((SNS_SEARCH_OBJECT_CGI, Cow::Borrowed(SNS_SEARCH_OBJECT_PATH), req))
                },
                |_, raw| decode_sns_search_object_response(raw),
                &before_submit,
            )
            .await
            {
                Ok(sns_reply) => merge_web_search_reply(&mut merged, sns_reply),
                Err(e) => last_err = Some(e),
            }
        }
        if merged.items.is_empty() && cursor_str.is_empty() {
            let sns_routes = [
                (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20u32, 8u64),
                (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 3u32, 8u64),
            ];
            let mut web_moments = WebSearchReply::default();
            let _ = try_web_search_routes(
                rpc,
                &sns_routes,
                &q,
                &cat,
                offset,
                &search_id,
                &session_id,
                &[("verticalType", "moments")],
                &mut web_moments,
                &mut last_err,
                &before_submit,
            )
            .await;
            for mut item in web_moments.items {
                let is_pure_moment = item.sns_feed_id.is_some()
                    || item.item_type.as_deref() == Some("moments")
                    || (item.biz_username.is_none()
                        && item.weapp_username.is_none()
                        && item.weapp_app_id.is_none()
                        && item.finder_object_id.is_none()
                        && item.listen_id.is_none()
                        && !item.url.contains("mp.weixin.qq.com")
                        && (item.sns_publisher.is_some() || item.sns_create_time.is_some()));
                if is_pure_moment {
                    item.category = "moments".into();
                    item.item_type = Some("moments".into());
                    push_unique_search_item(&mut merged.items, item);
                }
            }
            if !merged.items.is_empty() {
                merged.has_more = web_moments.has_more;
                merged.next_offset = web_moments.next_offset;
            }
        }
        if !merged.items.is_empty() {
            return Ok(merged);
        }
        if let Some(err) = last_err {
            if !wechat_ext_rpc::is_session_rejected_any(&err) {
                return Err(err);
            }
        }
        return Ok(merged);
    }

    // 0b. WeChat Index (`businessType = 8192`) self-contained early return:
    // NEVER fall through to PardusSearch (CGI 1076), businessType=0 web search, or SearchContact.
    if matches!(cat.as_str(), "wxindex" | "index" | "wechatindex") {
        if offset > 0 {
            return Ok(WebSearchReply::default());
        }
        let idx_routes = [
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 22u32, 8192u64), // S1S_VERTICAL
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 14u32, 8192u64), // VERTICAL
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20u32, 8192u64), // S1S
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 3u32, 8192u64),  // GLOBAL
        ];
        let _ = try_web_search_routes(
            rpc,
            &idx_routes,
            &q,
            &cat,
            0,
            &search_id,
            &session_id,
            &[],
            &mut merged,
            &mut last_err,
            &before_submit,
        )
        .await;

        if merged.items.is_empty() {
            for scene in [22u32, 20u32] {
                let req_json = serde_json::json!({
                    "IsHomePage": 0,
                    "Keyword": q,
                    "Offset": 0,
                    "BusinessType": "8192",
                    "CliVersion": WEB_SEARCH_CLI_VERSION,
                    "Scene": scene,
                    "SearchID": search_id,
                    "SceneActionType": 1,
                    "Language": "zh_CN",
                    "SessionID": session_id,
                    "SugID": "",
                    "DisplayPattern": 2,
                    "ExtReqParams": [],
                    "NumConditions": [],
                    "TagInfo": {},
                    "MatchUserList": [],
                })
                .to_string();
                if let Ok(resp_json) = h5_ext_transfer_guarded(
                    rpc,
                    "search",
                    H5_SEARCH_URL,
                    u32::from(MM_PC_WEB_SEARCH_CGI),
                    MM_PC_WEB_SEARCH_PATH,
                    &req_json,
                    &before_submit,
                )
                .await
                {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&resp_json) {
                        extract_search_json_full(
                            &val,
                            "wxindex",
                            &mut merged.items,
                            &mut merged.suggestions,
                            &mut merged.related_queries,
                        );
                    }
                }
                if !merged.items.is_empty() {
                    break;
                }
            }
        }

        if merged.items.is_empty() {
            let comm_req = serde_json::json!({
                "query": q,
                "keyword": q,
                "offset": 0,
                "businessType": 8192u64,
                "scene": 22,
                "h5Version": WEB_SEARCH_CLI_VERSION,
                "searchId": search_id,
                "sessionId": session_id,
                "language": "zh_CN",
            })
            .to_string();
            let req_id_copy = request_id.clone();
            if let Ok(reply) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    Ok((
                        SEARCH_WEB_QUERY_CGI,
                        Cow::Borrowed(SEARCH_WEB_QUERY_PATH),
                        encode_search_web_query_request(&comm_req, &req_id_copy)?,
                    ))
                },
                |_, raw| decode_search_json_or_pb(raw, "wxindex"),
                &before_submit,
            )
            .await
            {
                merge_web_search_reply(&mut merged, reply);
            }
        }

        if merged.items.is_empty() {
            let q_copy = q.clone();
            let sid_copy = search_id.clone();
            let sess_copy = session_id.clone();
            if let Ok(reply) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    Ok((
                        MM_PC_WEB_SEARCH_CGI,
                        Cow::Borrowed(MM_PC_WEB_SEARCH_PATH),
                        encode_web_search_request_with_offset(&q_copy, 8192, 22, 0, &sid_copy, &sess_copy)?,
                    ))
                },
                |_, raw| decode_search_json_or_pb(raw, "wxindex"),
                &before_submit,
            )
            .await
            {
                merge_web_search_reply(&mut merged, reply);
            }
        }

        // Last-resort fallback: query comprehensive search with "<q> 微信指数",
        // keeping only genuine wxindex cards via strict retain below.
        if merged.items.is_empty() {
            let idx_query = if q.contains("微信指数") {
                q.clone()
            } else {
                format!("{q} 微信指数")
            };
            let fallback_routes = [(MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20u32, 0u64)];
            let _ = try_web_search_routes(
                rpc,
                &fallback_routes,
                &idx_query,
                "wxindex",
                0,
                &search_id,
                &session_id,
                &[],
                &mut merged,
                &mut last_err,
                &before_submit,
            )
            .await;

            if merged.items.is_empty() {
                let req_json = serde_json::json!({
                    "IsHomePage": 1,
                    "Keyword": idx_query,
                    "Offset": 0,
                    "BusinessType": "0",
                    "CliVersion": WEB_SEARCH_CLI_VERSION,
                    "Scene": 20,
                    "SearchID": search_id,
                    "SceneActionType": 1,
                    "Language": "zh_CN",
                    "SessionID": session_id,
                    "SugID": "",
                    "DisplayPattern": 2,
                    "ExtReqParams": [],
                    "NumConditions": [],
                    "TagInfo": {},
                    "MatchUserList": [],
                })
                .to_string();
                if let Ok(resp_json) = h5_ext_transfer_guarded(
                    rpc,
                    "search",
                    H5_SEARCH_URL,
                    u32::from(MM_PC_WEB_SEARCH_CGI),
                    MM_PC_WEB_SEARCH_PATH,
                    &req_json,
                    &before_submit,
                )
                .await
                {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&resp_json) {
                        extract_search_json_full(
                            &val,
                            "wxindex",
                            &mut merged.items,
                            &mut merged.suggestions,
                            &mut merged.related_queries,
                        );
                    }
                }
            }
        }

        merged.items.retain(|it| {
            it.item_type.as_deref() == Some("wxindex")
                && (it.index_value.is_some() || !it.index_series.is_empty())
        });
        merged.related_queries.clear();
        merged.has_more = false;
        merged.next_offset = 0;

        if !merged.items.is_empty() {
            return Ok(merged);
        }
        if let Some(err) = last_err {
            if !wechat_ext_rpc::is_session_rejected_any(&err) {
                return Err(err);
            }
        }
        return Ok(merged);
    }

    // 1. Native iOS PardusSearch (CGI 1076) on initial query for instant structured results
    if offset == 0 && !matches!(cat.as_str(), "channels" | "finder" | "video") {
        let q_p = q.clone();
        let sess_p = session_id.clone();
        let req_p = request_id.clone();
        let cat_p = cat.clone();
        match call_cgi_ios_first(
            rpc,
            move |_, _| {
                Ok((
                    PARDUS_SEARCH_CGI,
                    Cow::Borrowed(PARDUS_SEARCH_PATH),
                    encode_pardus_search_request(&q_p, business_type, 3, &sess_p, &req_p)?,
                ))
            },
            move |_, raw| decode_pardus_search_resp(raw, &cat_p),
            &before_submit,
        )
        .await
        {
            Ok(pardus) => merge_web_search_reply(&mut merged, pardus),
            Err(e) => last_err = Some(e),
        }
    }

    // 2. Native iOS WebSearch routes tailored per WeChat 8.0.81 vertical businessType
    let mut native_routes: Vec<(u16, &'static str, u32, u64)> = match cat.as_str() {
        "channels" | "finder" | "video" => vec![
            (WEB_FINDER_SEARCH_CGI, WEB_FINDER_SEARCH_PATH, 20, 4_194_304),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 4_194_304),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 8_388_608),
        ],
        "serviceAccounts" | "serviceAccount" => vec![
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 52),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 1),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 3, 52),
        ],
        "weapp" | "miniProgram" => vec![
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 64),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 262_208),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 262_144),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 3, 64),
        ],
        "service" | "services" => vec![
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 20_971_520),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 64),
        ],
        _ => vec![
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, business_type),
            (MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 3, business_type),
        ],
    };
    if business_type != 0 && !matches!(cat.as_str(), "all") {
        native_routes.push((MM_WEB_SEARCH_CGI, MM_WEB_SEARCH_PATH, 20, 0));
    }

    let extra_kv: Vec<(&str, &str)> = match cat.as_str() {
        "qa" | "wenda" => vec![("verticalType", "wenda")],
        "news" => vec![("verticalType", "news")],
        "shop" | "goods" => vec![("verticalType", "goods")],
        "novel" | "book" => vec![("verticalType", "novel")],
        "wiki" | "baike" => vec![("verticalType", "baike")],
        "serviceAccounts" | "serviceAccount" => vec![("verticalType", "service_account")],
        _ => Vec::new(),
    };

    if try_web_search_routes(
        rpc,
        &native_routes,
        &q,
        &cat,
        offset,
        &search_id,
        &session_id,
        &extra_kv,
        &mut merged,
        &mut last_err,
        &before_submit,
    )
    .await
    {
        if matches!(cat.as_str(), "officialAccounts" | "serviceAccounts" | "all") && offset == 0 {
            let q_contact = q.clone();
            let is_svc_tab = matches!(cat.as_str(), "serviceAccounts" | "serviceAccount");
            if let Ok(items) = call_cgi_with_ios_fallback(
                rpc,
                move |state, ios| {
                    let req = p::message(&[
                        p::bytes(1, &base_req_for(state, ios)?),
                        p::bytes(2, &sk_string(&q_contact)?),
                        p::uint(3, 0),
                        p::uint(5, 3),
                        p::uint(6, 1),
                    ])?;
                    Ok((SEARCH_CONTACT_CGI, Cow::Borrowed(SEARCH_CONTACT_PATH), req))
                },
                |_, raw| decode_search_contact_resp(raw),
                &before_submit,
            )
            .await
            {
                for mut item in items {
                    if is_svc_tab {
                        item.category = cat.clone();
                        item.item_type = Some("serviceAccount".into());
                        item.is_service_account = Some(true);
                    }
                    push_unique_search_item(&mut merged.items, item);
                }
            }
        }
        return Ok(merged);
    }

    // 3. SearchWebQuery (CGI 2975) + PC WebSearch (6423) + H5 transfer fallback
    if merged.items.is_empty() {
        let comm_req = serde_json::json!({
            "query": q,
            "keyword": q,
            "offset": offset,
            "businessType": business_type,
            "scene": 20,
            "category": cat,
            "h5Version": WEB_SEARCH_CLI_VERSION,
            "searchId": search_id,
            "sessionId": session_id,
            "language": "zh_CN",
        })
        .to_string();
        let req_id_copy = request_id.clone();
        let cat_copy = cat.clone();
        if let Ok(reply) = call_cgi_ios_first(
            rpc,
            move |_, _| {
                Ok((
                    SEARCH_WEB_QUERY_CGI,
                    Cow::Borrowed(SEARCH_WEB_QUERY_PATH),
                    encode_search_web_query_request(&comm_req, &req_id_copy)?,
                ))
            },
            move |_, raw| decode_search_json_or_pb(raw, &cat_copy),
            &before_submit,
        )
        .await
        {
            merge_web_search_reply(&mut merged, reply);
        }
    }

    if merged.items.is_empty() {
        let q_copy = q.clone();
        let sid_copy = search_id.clone();
        let sess_copy = session_id.clone();
        let cat_copy = cat.clone();
        if let Ok(reply) = call_cgi_ios_first(
            rpc,
            move |_, _| {
                Ok((
                    MM_PC_WEB_SEARCH_CGI,
                    Cow::Borrowed(MM_PC_WEB_SEARCH_PATH),
                    encode_web_search_request_with_offset(&q_copy, business_type, 22, offset, &sid_copy, &sess_copy)?,
                ))
            },
            move |_, raw| decode_search_json_or_pb(raw, &cat_copy),
            &before_submit,
        )
        .await
        {
            merge_web_search_reply(&mut merged, reply);
        }
    }

    if merged.items.is_empty() {
        let req_json = serde_json::json!({
            "IsHomePage": 0,
            "Keyword": q,
            "Offset": offset,
            "BusinessType": business_type.to_string(),
            "CliVersion": WEB_SEARCH_CLI_VERSION,
            "Scene": 22,
            "SearchID": search_id,
            "SceneActionType": 1,
            "Language": "zh_CN",
            "SessionID": session_id,
            "SugID": "",
            "DisplayPattern": 2,
            "ExtReqParams": [],
            "NumConditions": [],
            "TagInfo": {},
            "MatchUserList": [],
        })
        .to_string();
        if let Ok(resp_json) = h5_ext_transfer_guarded(
            rpc,
            "search",
            H5_SEARCH_URL,
            u32::from(MM_PC_WEB_SEARCH_CGI),
            MM_PC_WEB_SEARCH_PATH,
            &req_json,
            &before_submit,
        )
        .await
        {
            if let Ok(val) = serde_json::from_str::<serde_json::Value>(&resp_json) {
                extract_search_json_full(&val, &cat, &mut merged.items, &mut merged.suggestions, &mut merged.related_queries);
            }
        }
    }

    if merged.items.is_empty() && matches!(cat.as_str(), "officialAccounts" | "all") && offset == 0 {
        let q_contact = q.clone();
        if let Ok(items) = call_cgi_with_ios_fallback(
            rpc,
            move |state, ios| {
                let req = p::message(&[
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::bytes(2, &sk_string(&q_contact)?),
                    p::uint(3, 0),
                    p::uint(5, 3),
                    p::uint(6, 1),
                ])?;
                Ok((SEARCH_CONTACT_CGI, Cow::Borrowed(SEARCH_CONTACT_PATH), req))
            },
            |_, raw| decode_search_contact_resp(raw),
            &before_submit,
        )
        .await
        {
            for item in items {
                push_unique_search_item(&mut merged.items, item);
            }
        }
    }

    if !merged.items.is_empty() || !merged.suggestions.is_empty() || !merged.related_queries.is_empty() {
        return Ok(merged);
    }
    if let Some(err) = last_err {
        return Err(err);
    }
    Ok(merged)
}

// ============================================================================
// 3. WeChat TextStatus (微信状态)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TextStatusIconItem {
    pub icon_id: String,
    pub label: String,
    pub group_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TextStatusRecord {
    pub status_id: String,
    pub icon_id: String,
    pub topic_title: Option<String>,
    pub description: String,
    pub create_time: u32,
    pub liked_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TextStatusReply {
    pub icons: Vec<TextStatusIconItem>,
    pub histories: Vec<TextStatusRecord>,
    pub published_status_id: Option<String>,
}

pub fn encode_mod_text_status_with_base(
    state: &AccountState,
    icon_id: &str,
    icon_label: Option<&str>,
    description: &str,
    clear: bool,
    existing_id: Option<&str>,
    ios: bool,
) -> Result<Vec<u8>> {
    encode_mod_text_status_ext_with_base(
        state,
        icon_id,
        icon_label,
        description,
        clear,
        existing_id,
        None,
        None,
        None,
        None,
        ios,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn encode_mod_text_status_ext_with_base(
    state: &AccountState,
    icon_id: &str,
    icon_label: Option<&str>,
    description: &str,
    clear: bool,
    existing_id: Option<&str>,
    background_id: Option<&str>,
    poi_name: Option<&str>,
    longitude: Option<f64>,
    latitude: Option<f64>,
    ios: bool,
) -> Result<Vec<u8>> {
    let desc = description.trim();
    ensure!(desc.chars().count() <= 140, "invalid_text_status_desc");
    let ext_info = if clear {
        String::new()
    } else {
        let now = wechat_protocol::wire::unix_time().unwrap_or(0);
        let icon = if icon_id.trim().is_empty() { "1010" } else { icon_id.trim() };
        let title = icon_label
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(desc);
        let mut topic_fields = vec![
            p::bytes(1, icon.as_bytes()),
            p::bytes(10, icon.as_bytes()),
            p::bytes(13, icon.as_bytes()),
        ];
        if !title.is_empty() {
            topic_fields.push(p::bytes(17, title.as_bytes()));
        }
        topic_fields.push(p::bytes(28, b"zh_CN"));
        let topic_info = p::message(&topic_fields)?;
        let client_msg_id = format!("lt_{now}");
        let bg_id = background_id
            .map(str::trim)
            .filter(|s| !s.is_empty() && s.len() <= 128)
            .unwrap_or("text_state_default_image_2");
        let lng = longitude.unwrap_or(0.0);
        let lat = latitude.unwrap_or(0.0);
        let mut ext_fields = vec![
            double(1, lng),
            double(2, lat),
            p::uint(3, 0),
            p::bytes(4, &topic_info),
            p::uint(9, 0),
            p::bytes(10, desc.as_bytes()),
            p::uint(11, u64::from(now)),
            p::uint(12, u64::from(now.saturating_add(86_400))),
            p::uint(15, 0),
            p::bytes(18, bg_id.as_bytes()),
            p::uint(26, 0),
            p::bytes(31, desc.as_bytes()),
            p::bytes(33, client_msg_id.as_bytes()),
            p::uint(37, 0),
        ];
        if let Some(poi) = poi_name.map(str::trim).filter(|s| !s.is_empty() && s.chars().count() <= 80) {
            ext_fields.push(p::bytes(34, poi.as_bytes()));
        }
        let status_ext = p::message(&ext_fields)?;
        STANDARD.encode(status_ext)
    };
    let mut fields = vec![
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, ext_info.as_bytes()),
    ];
    if let Some(id) = existing_id.filter(|s| !s.is_empty()) {
        fields.push(p::bytes(4, id.as_bytes()));
    }
    fields.push(p::uint(5, 0));
    p::message(&fields)
}

pub fn encode_mod_text_status(
    state: &AccountState,
    icon_id: &str,
    description: &str,
    clear: bool,
    existing_id: Option<&str>,
) -> Result<Vec<u8>> {
    encode_mod_text_status_with_base(state, icon_id, None, description, clear, existing_id, false)
}

fn decode_status_ext_info(raw_ext: &str) -> (String, Option<String>, String, u32) {
    let trimmed = raw_ext.trim();
    if let Ok(decoded_bytes) = STANDARD.decode(trimmed) {
        if let Ok(ef) = p::decode(&decoded_bytes) {
            let desc = opt_str(&ef, 10)
                .ok()
                .flatten()
                .or_else(|| opt_str(&ef, 31).ok().flatten())
                .unwrap_or_default();
            let topic_fields = p::optional_data(&ef, 4)
                .ok()
                .flatten()
                .and_then(|tb| p::decode(tb).ok());
            let icon_id = topic_fields
                .as_ref()
                .and_then(|tf| {
                    opt_str(tf, 10)
                        .ok()
                        .flatten()
                        .or_else(|| {
                            repeated_bytes(tf, 27)
                                .into_iter()
                                .find_map(|cb| p::decode(cb).ok().and_then(|cp| opt_str(&cp, 1).ok().flatten()))
                        })
                        .or_else(|| opt_str(tf, 1).ok().flatten())
                })
                .unwrap_or_default();
            let topic_title = topic_fields.as_ref().and_then(|tf| {
                opt_str(tf, 17)
                    .ok()
                    .flatten()
                    .or_else(|| opt_str(tf, 4).ok().flatten())
            });
            let ct = opt_u32(&ef, 11).ok().flatten().unwrap_or(0);
            return (icon_id, topic_title, desc, ct);
        }
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(trimmed) {
        return (
            v.get("iconId").and_then(|x| x.as_str()).unwrap_or("").to_owned(),
            v.get("topicTitle").and_then(|x| x.as_str()).map(str::to_owned),
            v.get("description").and_then(|x| x.as_str()).unwrap_or("").to_owned(),
            0,
        );
    }
    // Never dump raw base64 blobs into UI descriptions.
    if trimmed.len() > 64 && !trimmed.contains(' ') && trimmed.is_ascii() {
        return (String::new(), None, String::new(), 0);
    }
    (String::new(), None, trimmed.to_owned(), 0)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct DecodedTextStatus {
    pub status_id: String,
    pub icon_id: String,
    pub topic_title: Option<String>,
    pub description: String,
    pub create_time: u32,
    pub expire_time: u32,
}

/// Decode a status from the three contact fields (`textStatusId`, `textStatus`,
/// `textStatusExtInfo`). Returns `None` when the contact has no status at all.
pub fn decode_status_ext_info_full(
    status_id: Option<&str>,
    text_status: Option<&str>,
    ext_info: Option<&str>,
) -> Option<DecodedTextStatus> {
    let sid = status_id.map(str::trim).unwrap_or("").to_owned();
    let mut icon_id = String::new();
    let mut topic_title = None;
    let mut description = String::new();
    let mut create_time = 0u32;
    let mut expire_time = 0u32;
    if let Some(raw) = ext_info.map(str::trim).filter(|s| !s.is_empty()) {
        let r = decode_status_ext_info(raw);
        icon_id = r.0;
        topic_title = r.1;
        description = r.2;
        create_time = r.3;
        if let Ok(bytes) = STANDARD.decode(raw) {
            if let Ok(ef) = p::decode(&bytes) {
                expire_time = opt_u32(&ef, 12).ok().flatten().unwrap_or(0);
            }
        }
    }
    if description.is_empty() {
        if let Some(t) = text_status
            .map(str::trim)
            .filter(|s| !s.is_empty() && !(s.len() > 64 && !s.contains(' ') && s.is_ascii()))
        {
            description = t.to_owned();
        }
    }
    if expire_time == 0 && create_time > 0 {
        expire_time = create_time.saturating_add(86_400);
    }
    if sid.is_empty() && icon_id.is_empty() && topic_title.is_none() && description.is_empty() {
        return None;
    }
    Some(DecodedTextStatus {
        status_id: sid,
        icon_id,
        topic_title,
        description,
        create_time,
        expire_time,
    })
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FriendTextStatusItem {
    pub username: String,
    pub status_id: String,
    pub icon_id: String,
    pub topic_title: Option<String>,
    pub description: String,
    pub create_time: u32,
    pub expire_time: u32,
}

/// Read friends' current statuses from `GetContact` (ModContact tags 69/77/79).
pub async fn fetch_friends_text_statuses_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    usernames: &[String],
    before_submit: F,
) -> Result<Vec<FriendTextStatusItem>> {
    let mut seen = std::collections::HashSet::new();
    let mut names: Vec<String> = Vec::new();
    for u in usernames {
        let t = u.trim();
        if t.is_empty()
            || t.len() > 128
            || t.contains('@')
            || t.chars().any(char::is_whitespace)
            || t.starts_with("gh_")
            || !seen.insert(t.to_owned())
        {
            continue;
        }
        names.push(t.to_owned());
        if names.len() >= 200 {
            break;
        }
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as u32)
        .unwrap_or(0);
    let mut out = Vec::new();
    for chunk in names.chunks(20) {
        let chunk_names: Vec<String> = chunk.to_vec();
        let raw = call_cgi_ios_first(
            rpc,
            move |state, ios| {
                let mut fields = vec![
                    p::bytes(1, &base_req_for(state, ios)?),
                    p::uint(2, chunk_names.len() as u64),
                ];
                for n in &chunk_names {
                    fields.push(p::bytes(3, &sk_string(n)?));
                }
                Ok((GET_CONTACT_CGI, Cow::Borrowed(GET_CONTACT_PATH), p::message(&fields)?))
            },
            |_, raw| {
                ensure!(raw.len() <= MAX_MESSAGE_BYTES, "get_contact_too_large");
                let f = p::decode(raw)?;
                check_base_response(ExtensionService::Ecosystem, &f)?;
                Ok(raw.to_vec())
            },
            &before_submit,
        )
        .await;
        let Ok(raw) = raw else { continue };
        let Ok(f) = p::decode(&raw) else { continue };
        for cb in repeated_bytes(&f, 3) {
            let Ok(cf) = p::decode(cb) else { continue };
            let username = opt_bytes(&cf, 1)
                .ok()
                .flatten()
                .and_then(decode_sk_or_utf8)
                .unwrap_or_default();
            if username.trim().is_empty() {
                continue;
            }
            let sid = opt_str(&cf, 77).ok().flatten();
            let ts = opt_str(&cf, 69).ok().flatten();
            let ext = opt_str(&cf, 79).ok().flatten();
            let Some(d) = decode_status_ext_info_full(sid.as_deref(), ts.as_deref(), ext.as_deref()) else {
                continue;
            };
            if d.expire_time != 0 && d.expire_time <= now {
                continue;
            }
            out.push(FriendTextStatusItem {
                username: username.trim().to_owned(),
                status_id: d.status_id,
                icon_id: d.icon_id,
                topic_title: d.topic_title,
                description: d.description,
                create_time: d.create_time,
                expire_time: d.expire_time,
            });
        }
    }
    Ok(out)
}

pub async fn mod_text_status_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    icon_id: &str,
    icon_label: Option<&str>,
    description: &str,
    clear: bool,
    existing_id: Option<&str>,
    before_submit: F,
) -> Result<TextStatusReply> {
    mod_text_status_ext_guarded(
        rpc,
        icon_id,
        icon_label,
        description,
        clear,
        existing_id,
        None,
        None,
        None,
        None,
        before_submit,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn mod_text_status_ext_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    icon_id: &str,
    icon_label: Option<&str>,
    description: &str,
    clear: bool,
    existing_id: Option<&str>,
    background_id: Option<&str>,
    poi_name: Option<&str>,
    longitude: Option<f64>,
    latitude: Option<f64>,
    before_submit: F,
) -> Result<TextStatusReply> {
    let icon = icon_id.to_owned();
    let label = icon_label.map(str::to_owned);
    let desc = description.to_owned();
    let existing = existing_id.map(str::to_owned);
    let bg = background_id.map(str::to_owned);
    let poi = poi_name.map(str::to_owned);
    call_cgi_ios_first(
        rpc,
        |state, ios| {
            Ok((
                MOD_TEXT_STATUS_CGI,
                Cow::Borrowed(MOD_TEXT_STATUS_PATH),
                encode_mod_text_status_ext_with_base(
                    state,
                    &icon,
                    label.as_deref(),
                    &desc,
                    clear,
                    existing.as_deref(),
                    bg.as_deref(),
                    poi.as_deref(),
                    longitude,
                    latitude,
                    ios,
                )?,
            ))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "text_status_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(TextStatusReply {
                icons: vec![],
                histories: vec![],
                published_status_id: opt_str(&f, 2)?,
            })
        },
        before_submit,
    )
    .await
}


// ============================================================================
// 4. Ting Audio Hub (听一听)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingTrackItem {
    pub listen_id: String,
    pub title: String,
    pub author: String,
    pub cover_url: Option<String>,
    pub audio_url: Option<String>,
    pub web_url: Option<String>,
    pub duration_ms: u32,
    pub category_id: Option<String>,
    pub item_type: u32,
    pub is_liked: bool,
    pub is_playable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_desc: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_nickname: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_avatar_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_is_like: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_story_abstract: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub music_story_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_comment: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub public_time_wording: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub section_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommend_users_count: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingCategoryItem {
    pub category_id: String,
    pub name: String,
    pub sub_title: String,
    pub cover_url: Option<String>,
    pub item_count: u32,
    pub category_type: u32,
    pub is_liked: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommend_info_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_listen_ids: Vec<String>,
    #[serde(default)]
    pub list_type: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommend_desc: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub other_covers: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub friend_avatars: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jump_category_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discover_line_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discover_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingCardItem {
    pub card_id: String,
    pub category_id: Option<String>,
    pub listen_id: Option<String>,
    pub title: String,
    pub sub_title: String,
    pub cover_url: Option<String>,
    pub card_type: u32,
    pub item_count: u32,
    pub is_liked: bool,
    pub preview_tracks: Vec<TingTrackItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommend_info_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_listen_ids: Vec<String>,
    #[serde(default)]
    pub list_type: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recommend_desc: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub other_covers: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub friend_avatars: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jump_category_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discover_line_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discover_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingSectionItem {
    pub section_id: String,
    pub title: String,
    pub sub_title: String,
    pub cards: Vec<TingCardItem>,
    pub tracks: Vec<TingTrackItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingPlayInfo {
    pub listen_id: String,
    pub play_url: Option<String>,
    pub expire_time: u32,
    pub is_try: bool,
    pub is_limit_free: bool,
    pub is_no_copyright: bool,
    pub unplayable_msg: Option<String>,
    pub try_wording: Option<String>,
    pub duration_ms: u32,
    pub tts_text: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingUserConfig {
    #[serde(default)]
    pub is_personalized_recommend: bool,
    #[serde(default)]
    pub is_auto_play_relate_video: bool,
    #[serde(default)]
    pub is_show_in_dropdown: bool,
    #[serde(default)]
    pub use_sq_url_in_mobile_network: bool,
    #[serde(default)]
    pub is_shared_listen_radio_visible_to_friend: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingSyncItem {
    pub sync_id: String,
    #[serde(default)]
    pub item_type: u32,
    pub title: String,
    #[serde(default)]
    pub sub_title: String,
    #[serde(default)]
    pub desc: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub listen_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub category_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TingReply {
    pub tracks: Vec<TingTrackItem>,
    pub categories: Vec<TingCategoryItem>,
    pub sections: Vec<TingSectionItem>,
    pub lyric: Option<String>,
    pub liked: Option<bool>,
    pub subscribed: Option<bool>,
    pub added_to_playlist: Option<bool>,
    pub play_info: Option<TingPlayInfo>,
    pub has_more: bool,
    pub session_buffer_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub toast_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace_recommend_info_base64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canonical_category_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub translate_lyric: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub suggestions: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub like_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_like_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub comment_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_count: Option<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub friend_like_avatars: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub featured_comments: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_config: Option<TingUserConfig>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sync_items: Vec<TingSyncItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync_buffer_base64: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct TingActionInput<'a> {
    pub op: &'a str,
    pub listen_id: Option<&'a str>,
    pub category_id: Option<&'a str>,
    pub query: Option<&'a str>,
    pub search_type: Option<u32>,
    pub session_buffer_base64: Option<&'a str>,
    pub cancel_like: bool,
    pub item_type: Option<u32>,
    pub title: Option<&'a str>,
    pub author: Option<&'a str>,
    pub web_url: Option<&'a str>,
    pub recommend_info_base64: Option<&'a str>,
    pub top_listen_ids: &'a [String],
    pub category_type: Option<u32>,
    pub list_type: Option<u32>,
    pub jump_category_id: Option<&'a str>,
    pub discover_line_id: Option<&'a str>,
    pub discover_id: Option<&'a str>,
    pub user_config: Option<TingUserConfig>,
}

pub const TING_FEED_ID_LIST_CGI: u16 = 8657;
pub const TING_FEED_ID_LIST_PATH: &str = "/cgi-bin/mmlistenappsvr/listenfeedidlist";
pub const TING_DISCOVER_ITEM_CGI: u16 = 8541;
pub const TING_DISCOVER_ITEM_PATH: &str = "/cgi-bin/mmlistenappsvr/listendiscoveritem";
pub const TING_FEED_MIXED_LIST_CGI: u16 = 10812;
pub const TING_FEED_MIXED_LIST_PATH: &str = "/cgi-bin/mmlistenappsvr/listenfeedmixedlist";
pub const TING_CATEGORY_LIST_CGI: u16 = 22787;
pub const TING_CATEGORY_LIST_PATH: &str = "/cgi-bin/mmlistenappsvr/listencategorylist";
pub const TING_AUDIO_TTS_INFO_CGI: u16 = 20406;
pub const TING_AUDIO_TTS_INFO_PATH: &str = "/cgi-bin/mmlistenappsvr/listenaudiogetttsinfo";

/// Minimal `MMListenItem` context (`1=listenId, 2=type, 13=title, 14=author, 24=url`).
fn encode_listen_ctx(
    listen_id: &str,
    item_type: Option<u32>,
    title: Option<&str>,
    author: Option<&str>,
    web_url: Option<&str>,
) -> Result<Vec<u8>> {
    let mut f = vec![p::bytes(1, listen_id.as_bytes())];
    if let Some(t) = item_type {
        f.push(p::uint(2, u64::from(t)));
    }
    if let Some(t) = title.filter(|s| !s.is_empty()) {
        f.push(p::bytes(13, t.as_bytes()));
    }
    if let Some(a) = author.filter(|s| !s.is_empty()) {
        f.push(p::bytes(14, a.as_bytes()));
    }
    if let Some(u) = web_url.filter(|s| s.starts_with("http")) {
        f.push(p::bytes(24, u.as_bytes()));
    }
    p::message(&f)
}

fn push_unique_track(tracks: &mut Vec<TingTrackItem>, track: TingTrackItem) {
    if !tracks.iter().any(|t| t.listen_id == track.listen_id) {
        tracks.push(track);
    }
}

/// Decode `MMListenSimplePlayableInfo`: 1=listenId, 2=type, 3=title, 4=author, 5=cover, 6=duration.
fn decode_simple_playable_info(sf: &[p::Field]) -> Option<TingTrackItem> {
    let listen_id = opt_str(sf, 1).ok().flatten().unwrap_or_default();
    let title = opt_str(sf, 3).ok().flatten().unwrap_or_default();
    if listen_id.trim().is_empty() && title.trim().is_empty() {
        return None;
    }
    let author = opt_str(sf, 4).ok().flatten().unwrap_or_default();
    let cover_url = non_empty_http_url(opt_str(sf, 5).ok().flatten());
    let duration_ms = opt_u32(sf, 6).ok().flatten().unwrap_or(0);
    let item_type = opt_u32(sf, 2).ok().flatten().unwrap_or(0);
    Some(TingTrackItem {
        listen_id: listen_id.trim().to_owned(),
        title: if title.trim().is_empty() {
            "未命名音频".into()
        } else {
            title
        },
        author,
        cover_url,
        audio_url: None,
        web_url: None,
        duration_ms,
        category_id: None,
        item_type,
        is_liked: false,
        is_playable: true,
        source_desc: None,
        friend_nickname: None,
        friend_avatar_url: None,
        friend_username: None,
        friend_is_like: None,
        music_story_abstract: None,
        music_story_url: None,
        friend_comment: None,
        public_time_wording: None,
        section_name: None,
        recommend_users_count: None,
    })
}

#[derive(Default, Clone)]
struct TingRecommendMeta {
    source_desc: Option<String>,
    friend_nickname: Option<String>,
    friend_avatar_url: Option<String>,
    friend_username: Option<String>,
    friend_is_like: Option<bool>,
    music_story_abstract: Option<String>,
    music_story_url: Option<String>,
    friend_comment: Option<String>,
    public_time_wording: Option<String>,
    section_name: Option<String>,
    recommend_users_count: Option<u32>,
    avatars: Vec<String>,
}

fn apply_recommend_meta(track: &mut TingTrackItem, meta: &TingRecommendMeta) {
    if track.source_desc.is_none() {
        track.source_desc = meta.source_desc.clone();
    }
    if track.friend_nickname.is_none() {
        track.friend_nickname = meta.friend_nickname.clone();
    }
    if track.friend_avatar_url.is_none() {
        track.friend_avatar_url = meta.friend_avatar_url.clone();
    }
    if track.friend_username.is_none() {
        track.friend_username = meta.friend_username.clone();
    }
    if track.friend_is_like.is_none() {
        track.friend_is_like = meta.friend_is_like;
    }
    if track.music_story_abstract.is_none() {
        track.music_story_abstract = meta.music_story_abstract.clone();
    }
    if track.music_story_url.is_none() {
        track.music_story_url = meta.music_story_url.clone();
    }
    if track.friend_comment.is_none() {
        track.friend_comment = meta.friend_comment.clone();
    }
    if track.public_time_wording.is_none() {
        track.public_time_wording = meta.public_time_wording.clone();
    }
    if track.section_name.is_none() {
        track.section_name = meta.section_name.clone();
    }
    if track.recommend_users_count.is_none() {
        track.recommend_users_count = meta.recommend_users_count;
    }
}

struct PendingIdListTrack {
    listen_id: String,
    meta: TingRecommendMeta,
    simple_fallback: Option<TingTrackItem>,
}

struct DecodedIdListResponse {
    tracks: Vec<TingTrackItem>,
    pending: Vec<PendingIdListTrack>,
    has_more: bool,
    session_buffer_base64: Option<String>,
    replace_jump_cid: Option<String>,
    replace_recommend_info_base64: Option<String>,
    canonical_category_id: Option<String>,
    toast_message: Option<String>,
}

/// `MMListenFeedIdListResponse`: 2=results (MMListenIdListResult: 1=listenId, 2=recommendInfo,
/// 4=baseListenId, 6=listenItem, 7=relatedListenItem, 8=relatedItem, 9=simplePlayableInfo,
/// 19=sourceDesc, 20=echoItem), 3=sessionBuffer, 4=hasMore, 11=replaceRecommendInfo, 16=toastMessage.
fn decode_idlist_response(f: &[p::Field]) -> DecodedIdListResponse {
    let mut tracks = Vec::new();
    let mut pending: Vec<PendingIdListTrack> = Vec::new();
    for rb in repeated_bytes(f, 2) {
        let Ok(rf) = p::decode(rb) else { continue };
        let rec_bytes = p::optional_data(&rf, 2).ok().flatten();
        let mut meta = ting_recommend_friend_meta(rec_bytes);
        if let Some(sd) = opt_str(&rf, 19)
            .ok()
            .flatten()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
        {
            meta.source_desc = Some(sd);
        }
        if meta.section_name.is_none() {
            meta.section_name = opt_str(&rf, 18)
                .ok()
                .flatten()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty());
        }
        let mut got = false;
        for tag in [6u32, 7] {
            if let Ok(Some(ib)) = p::optional_data(&rf, tag) {
                if let Ok(it) = p::decode(ib) {
                    if let Some(mut track) = decode_mm_listen_item(&it) {
                        apply_recommend_meta(&mut track, &meta);
                        push_unique_track(&mut tracks, track);
                        got = true;
                        break;
                    }
                }
            }
        }
        // tag 8: MMListenRelatedItem (1=simplePlayableInfo, 3=item)
        if !got {
            if let Ok(Some(rel_b)) = p::optional_data(&rf, 8) {
                if let Ok(rel_f) = p::decode(rel_b) {
                    if let Ok(Some(inner_b)) = p::optional_data(&rel_f, 3) {
                        if let Ok(inner_f) = p::decode(inner_b) {
                            if let Some(mut track) = decode_mm_listen_item(&inner_f) {
                                apply_recommend_meta(&mut track, &meta);
                                push_unique_track(&mut tracks, track);
                                got = true;
                            }
                        }
                    }
                    if !got {
                        if let Ok(Some(sb)) = p::optional_data(&rel_f, 1) {
                            if let Ok(sf) = p::decode(sb) {
                                if let Some(mut track) = decode_simple_playable_info(&sf) {
                                    apply_recommend_meta(&mut track, &meta);
                                    push_unique_track(&mut tracks, track);
                                    got = true;
                                }
                            }
                        }
                    }
                    if !got {
                        if let Some(mut track) = decode_mm_listen_item(&rel_f) {
                            apply_recommend_meta(&mut track, &meta);
                            push_unique_track(&mut tracks, track);
                            got = true;
                        }
                    }
                }
            }
        }
        if got {
            continue;
        }
        // Check tag 20 (MMListenEchoItem: 2=ownerUserInfo, 3=quote, 5=musicItem)
        if let Ok(Some(eb)) = p::optional_data(&rf, 20) {
            if let Ok(ef) = p::decode(eb) {
                let (owner_nick, owner_head) = p::optional_data(&ef, 2)
                    .ok()
                    .flatten()
                    .map(decode_user_info)
                    .unwrap_or((None, None));
                if meta.friend_nickname.is_none() {
                    meta.friend_nickname = owner_nick.clone();
                }
                if meta.friend_avatar_url.is_none() {
                    meta.friend_avatar_url = owner_head;
                }
                if meta.source_desc.is_none() {
                    meta.source_desc = opt_str(&ef, 3)
                        .ok()
                        .flatten()
                        .map(|s| s.trim().to_owned())
                        .filter(|s| !s.is_empty())
                        .or(owner_nick);
                }
                if let Ok(Some(mb)) = p::optional_data(&ef, 5) {
                    if let Ok(mf) = p::decode(mb) {
                        if let Some(mut track) = decode_mm_listen_item(&mf) {
                            apply_recommend_meta(&mut track, &meta);
                            push_unique_track(&mut tracks, track);
                            continue;
                        }
                    }
                }
            }
        }
        let simple = p::optional_data(&rf, 9)
            .ok()
            .flatten()
            .and_then(|sb| p::decode(sb).ok())
            .and_then(|sf| decode_simple_playable_info(&sf));
        let lid = opt_str(&rf, 1)
            .ok()
            .flatten()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                opt_str(&rf, 4)
                    .ok()
                    .flatten()
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty())
            })
            .or_else(|| {
                simple
                    .as_ref()
                    .map(|t| t.listen_id.clone())
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or_default();
        if !lid.is_empty() {
            if !pending.iter().any(|p| p.listen_id == lid) {
                pending.push(PendingIdListTrack {
                    listen_id: lid,
                    meta,
                    simple_fallback: simple,
                });
            }
        } else if let Some(mut track) = simple {
            apply_recommend_meta(&mut track, &meta);
            push_unique_track(&mut tracks, track);
        } else if opt_str(&rf, 13).ok().flatten().is_some()
            || p::optional_data(&rf, 106).ok().flatten().is_some()
            || p::optional_data(&rf, 102).ok().flatten().is_some()
        {
            if let Some(mut track) = decode_mm_listen_item(&rf) {
                if !track.listen_id.is_empty() {
                    apply_recommend_meta(&mut track, &meta);
                    push_unique_track(&mut tracks, track);
                }
            }
        }
    }
    let has_more = opt_u32(f, 4).ok().flatten().unwrap_or(0) != 0;
    let session_buffer_base64 = opt_bytes(f, 3)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    let replace_rec_bytes = opt_bytes(f, 11)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty());
    let replace_recommend_info_base64 = replace_rec_bytes.map(|b| STANDARD.encode(b));
    let replace_jump_cid = replace_rec_bytes
        .and_then(|rb| p::decode(rb).ok())
        .and_then(|rf| {
            opt_str(&rf, 6)
                .ok()
                .flatten()
                .or_else(|| opt_str(&rf, 36).ok().flatten())
        })
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let canonical_category_id = opt_str(f, 9)
        .ok()
        .flatten()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let toast_message = opt_str(f, 16)
        .ok()
        .flatten()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    DecodedIdListResponse {
        tracks,
        pending,
        has_more,
        session_buffer_base64,
        replace_jump_cid,
        replace_recommend_info_base64,
        canonical_category_id,
        toast_message,
    }
}

/// `MMListenFeedMixedListResponse`: 2=results (MMListenAudioMixFeedItem:
/// 1=listenId, 3=listenItem, 4=categoryComposedItem), 3=sessionBuffer, 4=hasMore.
fn decode_mixed_list_response(
    f: &[p::Field],
) -> (Vec<TingTrackItem>, Vec<String>, bool, Option<String>) {
    let mut tracks = Vec::new();
    let mut pending_ids: Vec<String> = Vec::new();
    for rb in repeated_bytes(f, 2) {
        let Ok(rf) = p::decode(rb) else { continue };
        let mut got = false;
        // 3=listenItem (real MMListenAudioMixFeedItem), plus legacy wrapper tags 6, 2
        for tag in [3u32, 6, 2] {
            if let Ok(Some(ib)) = p::optional_data(&rf, tag) {
                if let Ok(it) = p::decode(ib) {
                    if let Some(track) = decode_mm_listen_item(&it) {
                        if !track.listen_id.is_empty() {
                            push_unique_track(&mut tracks, track);
                            got = true;
                            break;
                        }
                    }
                }
            }
        }
        // 4=categoryComposedItem (MMListenAudioCategoryComposedItem: 2=repeated exposeListenItem)
        if let Ok(Some(cb)) = p::optional_data(&rf, 4) {
            if let Ok(cf) = p::decode(cb) {
                for eb in repeated_bytes(&cf, 2) {
                    if let Ok(ef) = p::decode(eb) {
                        if let Some(track) = decode_mm_listen_item(&ef) {
                            if !track.listen_id.is_empty() {
                                push_unique_track(&mut tracks, track);
                                got = true;
                            }
                        }
                    }
                }
            }
        }
        if got {
            continue;
        }
        if opt_str(&rf, 13).ok().flatten().is_some()
            || p::optional_data(&rf, 106).ok().flatten().is_some()
            || p::optional_data(&rf, 102).ok().flatten().is_some()
        {
            if let Some(track) = decode_mm_listen_item(&rf) {
                if !track.listen_id.is_empty() {
                    push_unique_track(&mut tracks, track);
                    continue;
                }
            }
        }
        if let Ok(Some(lid)) = opt_str(&rf, 1) {
            let lid = lid.trim();
            if !lid.is_empty()
                && !tracks.iter().any(|t| t.listen_id == lid)
                && !pending_ids.iter().any(|id| id == lid)
            {
                pending_ids.push(lid.to_owned());
            }
        }
    }
    let has_more = opt_u32(f, 4).ok().flatten().unwrap_or(0) != 0;
    let sb = opt_bytes(f, 3)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    (tracks, pending_ids, has_more, sb)
}

fn non_empty_http_url(s: Option<String>) -> Option<String> {
    s.and_then(|v| {
        let t = v.trim();
        if t.starts_with("http://") || t.starts_with("https://") {
            Some(t.to_owned())
        } else {
            None
        }
    })
}

fn first_non_empty_url<I: IntoIterator<Item = Option<String>>>(candidates: I) -> Option<String> {
    candidates.into_iter().find_map(non_empty_http_url)
}

fn looks_like_direct_audio_url(url: &str) -> bool {
    let lower = url.trim().to_ascii_lowercase();
    if !(lower.starts_with("http://") || lower.starts_with("https://")) {
        return false;
    }
    if lower.contains("mp.weixin.qq.com/s") || lower.ends_with(".html") || lower.ends_with(".htm") {
        return false;
    }
    lower.contains(".mp3")
        || lower.contains(".m4a")
        || lower.contains(".aac")
        || lower.contains(".m3u8")
        || lower.contains(".ogg")
        || lower.contains(".wav")
        || lower.contains(".flac")
        || lower.contains("qqmusic")
        || lower.contains("stream")
        || lower.contains("audio")
        || lower.contains("music")
        || lower.contains("vkey=")
}

fn decode_cover_info_first_url(bytes: &[u8]) -> Option<String> {
    let cf = p::decode(bytes).ok()?;
    for cb in repeated_bytes(&cf, 2) {
        if let Ok(s) = std::str::from_utf8(cb) {
            if let Some(url) = non_empty_http_url(Some(s.to_owned())) {
                return Some(url);
            }
        }
    }
    non_empty_http_url(opt_str(&cf, 5).ok().flatten())
}

fn decode_user_info(bytes: &[u8]) -> (Option<String>, Option<String>) {
    let Ok(uf) = p::decode(bytes) else {
        return (None, None);
    };
    let nick = opt_str(&uf, 3).ok().flatten().filter(|s| !s.trim().is_empty());
    let head = non_empty_http_url(opt_str(&uf, 4).ok().flatten());
    (nick, head)
}

fn first_repeated_url(fields: &[p::Field], tag: u32) -> Option<String> {
    for b in repeated_bytes(fields, tag) {
        if let Ok(s) = std::str::from_utf8(b) {
            if let Some(url) = non_empty_http_url(Some(s.to_owned())) {
                return Some(url);
            }
        }
    }
    None
}

fn repeated_http_urls(fields: &[p::Field], tag: u32, max: usize) -> Vec<String> {
    let mut urls = Vec::new();
    for b in repeated_bytes(fields, tag) {
        if let Ok(s) = std::str::from_utf8(b) {
            if let Some(url) = non_empty_http_url(Some(s.to_owned())) {
                if !urls.contains(&url) {
                    urls.push(url);
                    if urls.len() >= max {
                        break;
                    }
                }
            }
        }
    }
    urls
}

fn ting_recommend_info_b64(bytes: Option<&[u8]>) -> Option<String> {
    bytes.filter(|b| !b.is_empty() && b.len() <= 64 * 1024).map(|b| STANDARD.encode(b))
}

fn recommend_info_has_server_ctx(bytes: Option<&[u8]>) -> bool {
    let Some(b) = bytes else { return false };
    let Ok(rf) = p::decode(b) else { return false };
    [5u32, 6, 11, 15, 30, 36, 51, 52].iter().any(|&tag| {
        p::optional_data(&rf, tag)
            .ok()
            .flatten()
            .is_some_and(|v| !v.is_empty())
    })
}

fn ting_recommend_desc(bytes: Option<&[u8]>) -> Option<String> {
    let rf = p::decode(bytes?).ok()?;
    opt_str(&rf, 2)
        .ok()
        .flatten()
        .or_else(|| opt_str(&rf, 12).ok().flatten())
        .or_else(|| {
            repeated_bytes(&rf, 16)
                .into_iter()
                .filter_map(|db| p::decode(db).ok())
                .find_map(|df| opt_str(&df, 2).ok().flatten().or_else(|| opt_str(&df, 1).ok().flatten()))
        })
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

/// Extract recommender and music story metadata from `MMListenRecommendInfo`.
fn ting_recommend_friend_meta(bytes: Option<&[u8]>) -> TingRecommendMeta {
    let Some(b) = bytes else {
        return TingRecommendMeta::default();
    };
    let explicit_desc = ting_recommend_desc(Some(b));
    let Ok(rf) = p::decode(b) else {
        return TingRecommendMeta {
            source_desc: explicit_desc,
            ..Default::default()
        };
    };
    let mut first_nick: Option<String> = None;
    let mut first_avatar: Option<String> = None;
    let mut first_username: Option<String> = None;
    let mut first_is_like: Option<bool> = None;
    let mut first_user_desc: Option<String> = None;
    let mut first_user_quote: Option<String> = None;
    let mut avatars: Vec<String> = Vec::new();
    let mut users_count: u32 = 0;

    // MMListenRecommendInfo: tag 3 = repeated User (2=username, 3=nickname, 4=headimg, 6=userInfo, 8=text, 9=desc, 10=isLike, 11=hashusername)
    for ub in repeated_bytes(&rf, 3) {
        if let Ok(uf) = p::decode(ub) {
            let (ui_nick, ui_head) = p::optional_data(&uf, 6)
                .ok()
                .flatten()
                .map(decode_user_info)
                .unwrap_or((None, None));
            let uname = opt_str(&uf, 2)
                .ok()
                .flatten()
                .or_else(|| opt_str(&uf, 11).ok().flatten())
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty());
            let nick = opt_str(&uf, 3)
                .ok()
                .flatten()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .or(ui_nick);
            let avatar = non_empty_http_url(opt_str(&uf, 4).ok().flatten()).or(ui_head);
            let is_like = opt_u32(&uf, 10).ok().flatten().map(|v| v != 0);
            let quote = opt_str(&uf, 8)
                .ok()
                .flatten()
                .or_else(|| opt_str(&uf, 9).ok().flatten())
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty());

            if uname.is_some() || nick.is_some() || avatar.is_some() {
                users_count = users_count.saturating_add(1);
            }
            if let Some(ref av) = avatar {
                if !avatars.contains(av) && avatars.len() < 4 {
                    avatars.push(av.clone());
                }
            }
            if first_username.is_none() {
                first_username = uname;
            }
            if first_nick.is_none() {
                first_nick = nick.clone();
            }
            if first_avatar.is_none() {
                first_avatar = avatar;
            }
            if first_is_like.is_none() {
                first_is_like = is_like;
            }
            if first_user_quote.is_none() && quote.is_some() {
                first_user_quote = quote.clone();
            }
            if first_user_desc.is_none() {
                first_user_desc = match (nick, quote) {
                    (Some(n), Some(q)) => Some(format!("{n}: {q}")),
                    (Some(n), None) => Some(format!("{n} 分享")),
                    (None, Some(q)) => Some(q),
                    (None, None) => None,
                };
            }
        }
    }

    // Fallback friend_is_like from tag 31 likeInfo (1=isLike, 2=showLikeIcon)
    if first_is_like.is_none() {
        if let Ok(Some(lb)) = p::optional_data(&rf, 31) {
            if let Ok(lf) = p::decode(lb) {
                if let Some(val) = opt_u32(&lf, 1).ok().flatten() {
                    if val != 0 {
                        first_is_like = Some(true);
                    }
                }
            }
        }
    }

    // MMListenRecommendInfo: tag 16 = repeated newDescList (8=publicTimeWording)
    let mut public_time_wording: Option<String> = None;
    for db in repeated_bytes(&rf, 16) {
        if let Ok(df) = p::decode(db) {
            if let Some(ptw) = opt_str(&df, 8)
                .ok()
                .flatten()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
            {
                public_time_wording = Some(ptw);
                break;
            }
        }
    }

    // MMListenRecommendInfo: tag 28 = clientRecommendInfo -> tag 2 = repeated friendComments (1=content, 2=commentUser), tag 3 = friendCommendListExtInfo -> tag 2 = descByAuthor, tag 3 = repeated MMListenMusicStory (1=url, 2=title, 6=abstract)
    let mut music_story_abstract: Option<String> = None;
    let mut music_story_url: Option<String> = None;
    let mut friend_comment: Option<String> = None;
    if let Ok(Some(cb)) = p::optional_data(&rf, 28) {
        if let Ok(cf) = p::decode(cb) {
            for fb in repeated_bytes(&cf, 2) {
                if let Ok(ff) = p::decode(fb) {
                    if let Some(content) = opt_str(&ff, 1)
                        .ok()
                        .flatten()
                        .map(|s| s.trim().to_owned())
                        .filter(|s| !s.is_empty())
                    {
                        if friend_comment.is_none() {
                            friend_comment = Some(content);
                        }
                    }
                    if let Ok(Some(cub)) = p::optional_data(&ff, 2) {
                        let (cu_nick, cu_head) = decode_user_info(cub);
                        let cu_uname = p::decode(cub).ok().and_then(|cuf| {
                            opt_str(&cuf, 1)
                                .ok()
                                .flatten()
                                .or_else(|| opt_str(&cuf, 2).ok().flatten())
                                .filter(|s| !s.trim().is_empty())
                        });
                        if let Some(ref av) = cu_head {
                            if !avatars.contains(av) && avatars.len() < 4 {
                                avatars.push(av.clone());
                            }
                        }
                        if first_nick.is_none() {
                            first_nick = cu_nick;
                        }
                        if first_avatar.is_none() {
                            first_avatar = cu_head;
                        }
                        if first_username.is_none() {
                            first_username = cu_uname;
                        }
                    }
                    if friend_comment.is_some() && first_nick.is_some() {
                        break;
                    }
                }
            }
            if let Ok(Some(eb)) = p::optional_data(&cf, 3) {
                if let Ok(ef) = p::decode(eb) {
                    for sb in repeated_bytes(&ef, 3) {
                        if let Ok(sf) = p::decode(sb) {
                            let abs = opt_str(&sf, 6)
                                .ok()
                                .flatten()
                                .or_else(|| opt_str(&sf, 2).ok().flatten())
                                .map(|s| s.trim().to_owned())
                                .filter(|s| !s.is_empty());
                            let url = non_empty_http_url(opt_str(&sf, 1).ok().flatten());
                            if music_story_abstract.is_none() {
                                music_story_abstract = abs;
                            }
                            if music_story_url.is_none() {
                                music_story_url = url;
                            }
                            if music_story_abstract.is_some() {
                                break;
                            }
                        }
                    }
                    if music_story_abstract.is_none() {
                        if let Ok(Some(dab)) = p::optional_data(&ef, 2) {
                            if let Ok(daf) = p::decode(dab) {
                                music_story_abstract = opt_str(&daf, 1)
                                    .ok()
                                    .flatten()
                                    .or_else(|| opt_str(&daf, 2).ok().flatten())
                                    .map(|s| s.trim().to_owned())
                                    .filter(|s| !s.is_empty());
                            }
                        }
                    }
                }
            }
        }
    }
    if friend_comment.is_none() {
        friend_comment = first_user_quote;
    }

    TingRecommendMeta {
        source_desc: explicit_desc.or(first_user_desc),
        friend_nickname: first_nick,
        friend_avatar_url: first_avatar,
        friend_username: first_username,
        friend_is_like: first_is_like,
        music_story_abstract,
        music_story_url,
        friend_comment,
        public_time_wording,
        section_name: None,
        recommend_users_count: (users_count > 1).then_some(users_count),
        avatars,
    }
}

fn decode_jump_info(bytes: &[u8]) -> (Option<String>, Option<TingTrackItem>) {
    let Ok(jf) = p::decode(bytes) else {
        return (None, None);
    };
    // MMListenJumpInfo: 6=simplePlaylistInfo (1=categoryId), 9=simplePlayableInfo
    let cid = p::optional_data(&jf, 6)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok())
        .and_then(|pf| opt_str(&pf, 1).ok().flatten())
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let track = p::optional_data(&jf, 9)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok())
        .and_then(|sf| decode_simple_playable_info(&sf));
    (cid, track)
}

fn ting_music_base_request_with_ctx(global_ctx: Option<&[u8]>) -> Result<Vec<u8>> {
    // MMListenMusicBaseOptions: WeChat 8.0.81 client capability flags (including 1=openThumbUpSwitch).
    let opts = p::message(&[
        boolean(1, true),
        boolean(10, true),
        boolean(11, true),
        boolean(12, true),
        boolean(14, true),
        boolean(17, true),
        boolean(18, true),
        boolean(19, true),
        boolean(20, true),
        boolean(21, true),
        boolean(22, true),
        boolean(23, true),
        boolean(31, true),
        boolean(33, true),
        boolean(35, true),
        boolean(45, true),
        boolean(48, true),
    ])?;
    let mut fields = Vec::new();
    if let Some(ctx) = global_ctx.filter(|b| !b.is_empty()) {
        fields.push(p::bytes(1, ctx));
    }
    fields.push(p::bytes(3, &opts));
    p::message(&fields)
}

fn ting_music_base_request() -> Result<Vec<u8>> {
    ting_music_base_request_with_ctx(None)
}

fn ting_utf8_list(fields: &[p::Field], tag: u32) -> Vec<String> {
    repeated_bytes(fields, tag)
        .into_iter()
        .filter_map(|b| std::str::from_utf8(b).ok())
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect()
}

/// Decode `MMListenItemResponse`: 2=results (`MMListenItemResponse_Result`: 1=listenId, 2=item).
fn decode_listen_item_response_items(f: &[p::Field]) -> Vec<TingTrackItem> {
    let mut out = Vec::new();
    for rb in repeated_bytes(f, 2) {
        let Ok(rf) = p::decode(rb) else { continue };
        let wrapper_id = opt_str(&rf, 1)
            .ok()
            .flatten()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        if let Ok(Some(ib)) = p::optional_data(&rf, 2) {
            if let Ok(it) = p::decode(ib) {
                if let Some(mut track) = decode_mm_listen_item(&it) {
                    if track.listen_id.is_empty() {
                        if let Some(wid) = wrapper_id {
                            track.listen_id = wid;
                        }
                    }
                    push_unique_track(&mut out, track);
                    continue;
                }
            }
        } else if opt_str(&rf, 13).ok().flatten().is_some()
            || p::optional_data(&rf, 106).ok().flatten().is_some()
            || p::optional_data(&rf, 102).ok().flatten().is_some()
        {
            if let Some(track) = decode_mm_listen_item(&rf) {
                push_unique_track(&mut out, track);
            }
        }
    }
    out
}

/// Resolve bare listen ids into playable items through `listenitem`.
async fn hydrate_ting_listen_ids_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    ids: &[String],
    category_id: &str,
    recommend: Option<&[u8]>,
    before_submit: &F,
) -> Vec<TingTrackItem> {
    let mut out: Vec<TingTrackItem> = Vec::new();
    for chunk in ids.chunks(30) {
        for req_type in [1u64, 0u64] {
            let chunk_ids: Vec<String> = chunk.to_vec();
            let cid = category_id.to_owned();
            let rec = recommend.map(|r| r.to_vec());
            let res = call_ting_raw(
                rpc,
                TING_LISTEN_ITEM_CGI,
                TING_LISTEN_ITEM_PATH,
                move |_, _| {
                    let mut fields: Vec<Vec<u8>> = Vec::new();
                    for id in &chunk_ids {
                        fields.push(p::bytes(2, id.as_bytes()));
                    }
                    fields.push(p::uint(3, req_type));
                    fields.push(p::uint(5, 1));
                    if !cid.is_empty() {
                        fields.push(p::bytes(6, cid.as_bytes()));
                    }
                    if let Some(ref r) = rec {
                        fields.push(p::bytes(9, r));
                    }
                    Ok(fields)
                },
                before_submit,
            )
            .await;
            let Ok(f) = res else { continue };
            let decoded = decode_listen_item_response_items(&f);
            let got = !decoded.is_empty();
            for track in decoded {
                push_unique_track(&mut out, track);
            }
            if got {
                break;
            }
        }
    }
    out
}

fn decode_mm_listen_category_item(cf: &[p::Field]) -> Option<TingCategoryItem> {
    let rec_bytes = p::optional_data(cf, 19).ok().flatten();
    let nested_id = |tag: u32| -> Option<String> {
        let b = p::optional_data(cf, tag).ok().flatten()?;
        let f = p::decode(b).ok()?;
        opt_str(&f, 1).ok().flatten().filter(|s| !s.trim().is_empty())
    };
    let jump_playlist_id = p::optional_data(cf, 45)
        .ok()
        .flatten()
        .and_then(|b| decode_jump_info(b).0);
    let relation_parent_id = p::optional_data(cf, 68)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok())
        .and_then(|rf| p::optional_data(&rf, 2).ok().flatten().map(|b| b.to_vec()))
        .and_then(|pb| p::decode(&pb).ok())
        .and_then(|pf| opt_str(&pf, 1).ok().flatten())
        .filter(|s| !s.trim().is_empty());
    let rec_cat_id = rec_bytes
        .and_then(|b| p::decode(b).ok())
        .and_then(|rf| {
            opt_str(&rf, 6)
                .ok()
                .flatten()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    opt_str(&rf, 36)
                        .ok()
                        .flatten()
                        .filter(|s| !s.trim().is_empty())
                })
        });
    let jump_category_id = rec_cat_id
        .as_ref()
        .filter(|j| !j.is_empty())
        .cloned();
    let category_id = opt_str(cf, 1)
        .ok()
        .flatten()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| nested_id(59))
        .or_else(|| nested_id(54))
        .or_else(|| nested_id(47))
        .or_else(|| nested_id(60))
        .or(jump_playlist_id)
        .or(relation_parent_id)
        .or(rec_cat_id)
        .unwrap_or_default();
    let jump_category_id = jump_category_id.filter(|j| j != &category_id);
    let recommend_desc = ting_recommend_desc(rec_bytes).or_else(|| {
        let b = p::optional_data(cf, 69).ok().flatten()?;
        let f = p::decode(b).ok()?;
        opt_str(&f, 2).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
    });
    let name = opt_str(cf, 2).ok().flatten().unwrap_or_default();
    if category_id.is_empty() && name.is_empty() {
        return None;
    }
    let (author_nick, author_head) = p::optional_data(cf, 20)
        .ok()
        .flatten()
        .map(decode_user_info)
        .unwrap_or((None, None));
    let cover_info_url = p::optional_data(cf, 27)
        .ok()
        .flatten()
        .and_then(decode_cover_info_first_url);
    let cover_url = first_non_empty_url([
        opt_str(cf, 5).ok().flatten(),
        first_repeated_url(cf, 26),
        cover_info_url,
        opt_str(cf, 9).ok().flatten(),
        author_head,
    ]);
    let friend_shared_sub = p::optional_data(cf, 61)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok())
        .and_then(|f| opt_str(&f, 7).ok().flatten());
    let shared_radio_sub = p::optional_data(cf, 69)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok())
        .and_then(|f| opt_str(&f, 1).ok().flatten());
    let display_name = if name.is_empty() { category_id.clone() } else { name };
    let sub_title = [
        opt_str(cf, 36).ok().flatten(),
        opt_str(cf, 18).ok().flatten(),
        friend_shared_sub,
        shared_radio_sub,
        opt_str(cf, 7).ok().flatten(),
        opt_str(cf, 6).ok().flatten(),
        author_nick,
    ]
    .into_iter()
    .flatten()
    .map(|s| s.trim().to_owned())
    .find(|s| !s.is_empty() && s != &display_name)
    .unwrap_or_default();

    let rec_meta = ting_recommend_friend_meta(rec_bytes);
    let rec_friend_avatars = rec_meta.avatars;
    let other_covers = repeated_http_urls(cf, 26, 4);

    Some(TingCategoryItem {
        category_id,
        name: display_name,
        sub_title,
        cover_url,
        item_count: opt_u32(cf, 14).ok().flatten().unwrap_or(0),
        category_type: opt_u32(cf, 8).ok().flatten().unwrap_or(0),
        is_liked: opt_u32(cf, 15).ok().flatten().unwrap_or(0) != 0,
        recommend_info_base64: ting_recommend_info_b64(rec_bytes),
        top_listen_ids: Vec::new(),
        list_type: opt_u32(cf, 38).ok().flatten().unwrap_or(0),
        recommend_desc,
        other_covers,
        friend_avatars: rec_friend_avatars,
        jump_category_id,
        discover_line_id: None,
        discover_id: None,
    })
}

fn decode_mm_listen_sub_category_item(cf: &[p::Field]) -> Option<TingCategoryItem> {
    let category_id = opt_str(cf, 1).ok().flatten().unwrap_or_default();
    let name = opt_str(cf, 3)
        .ok()
        .flatten()
        .or_else(|| opt_str(cf, 18).ok().flatten())
        .unwrap_or_default();
    if category_id.is_empty() && name.is_empty() {
        return None;
    }
    let cover_info_url = p::optional_data(cf, 17)
        .ok()
        .flatten()
        .and_then(decode_cover_info_first_url);
    let cover_url = first_non_empty_url([
        opt_str(cf, 5).ok().flatten(),
        cover_info_url,
        opt_str(cf, 9).ok().flatten(),
    ]);
    let display_name = if name.is_empty() { category_id.clone() } else { name };
    let sub_title = [
        opt_str(cf, 7).ok().flatten(),
        opt_str(cf, 6).ok().flatten(),
    ]
    .into_iter()
    .flatten()
    .map(|s| s.trim().to_owned())
    .find(|s| !s.is_empty() && s != &display_name)
    .unwrap_or_default();

    let rec_bytes = p::optional_data(cf, 16).ok().flatten();
    let friend_avatars = ting_recommend_friend_meta(rec_bytes).avatars;
    Some(TingCategoryItem {
        category_id,
        name: display_name,
        sub_title,
        cover_url,
        item_count: opt_u32(cf, 14).ok().flatten().unwrap_or(0),
        category_type: opt_u32(cf, 8).ok().flatten().unwrap_or(0),
        is_liked: opt_u32(cf, 15).ok().flatten().unwrap_or(0) != 0,
        recommend_info_base64: ting_recommend_info_b64(rec_bytes),
        top_listen_ids: Vec::new(),
        list_type: 0,
        recommend_desc: ting_recommend_desc(rec_bytes),
        other_covers: Vec::new(),
        friend_avatars,
        jump_category_id: None,
        discover_line_id: None,
        discover_id: None,
    })
}

fn card_from_category(cat: &TingCategoryItem, card_id: String, preview_tracks: Vec<TingTrackItem>) -> TingCardItem {
    let cover_url = cat
        .cover_url
        .clone()
        .or_else(|| cat.other_covers.first().cloned())
        .or_else(|| preview_tracks.iter().find_map(|t| t.cover_url.clone()));
    TingCardItem {
        card_id,
        category_id: Some(cat.category_id.clone()),
        listen_id: None,
        title: cat.name.clone(),
        sub_title: cat.sub_title.clone(),
        cover_url,
        card_type: cat.category_type,
        item_count: cat.item_count,
        is_liked: cat.is_liked,
        preview_tracks,
        recommend_info_base64: cat.recommend_info_base64.clone(),
        top_listen_ids: cat.top_listen_ids.clone(),
        list_type: cat.list_type,
        recommend_desc: cat.recommend_desc.clone(),
        other_covers: cat.other_covers.clone(),
        friend_avatars: cat.friend_avatars.clone(),
        jump_category_id: cat.jump_category_id.clone(),
        discover_line_id: None,
        discover_id: None,
    }
}

fn decode_mm_listen_item(it: &[p::Field]) -> Option<TingTrackItem> {
    // MMListenItem: 1=listenId, 2=type, 7=categoryId, 10=isLiked, 12=isPlayable,
    // 13=title, 14=author, 15=cover, 16=duration, 20=authorInfo, 24=url,
    // 102=articleInfo, 103=finderInfo, 105=broadcastInfo, 106=musicInfo
    let listen_id = opt_str(it, 1).ok().flatten().unwrap_or_default();
    let (author_info_nick, author_info_head) = p::optional_data(it, 20)
        .ok()
        .flatten()
        .map(decode_user_info)
        .unwrap_or((None, None));
    let music_fields = p::optional_data(it, 106)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok());
    let article_fields = p::optional_data(it, 102)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok());
    let finder_fields = p::optional_data(it, 103)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok());
    let broadcast_fields = p::optional_data(it, 105)
        .ok()
        .flatten()
        .and_then(|b| p::decode(b).ok());

    let title = opt_str(it, 13)
        .ok()
        .flatten()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| music_fields.as_ref().and_then(|mf| opt_str(mf, 1).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| article_fields.as_ref().and_then(|af| opt_str(af, 3).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| broadcast_fields.as_ref().and_then(|bf| opt_str(bf, 2).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| finder_fields.as_ref().and_then(|ff| opt_str(ff, 3).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .unwrap_or_default();
    if listen_id.is_empty() && title.is_empty() {
        return None;
    }

    let author = opt_str(it, 14)
        .ok()
        .flatten()
        .filter(|s| !s.trim().is_empty())
        .or(author_info_nick)
        .or_else(|| music_fields.as_ref().and_then(|mf| opt_str(mf, 2).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| article_fields.as_ref().and_then(|af| opt_str(af, 4).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| broadcast_fields.as_ref().and_then(|bf| opt_str(bf, 3).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .or_else(|| finder_fields.as_ref().and_then(|ff| opt_str(ff, 4).ok().flatten()).filter(|s| !s.trim().is_empty()))
        .unwrap_or_default();

    let cover_url = first_non_empty_url([
        opt_str(it, 15).ok().flatten(),
        music_fields.as_ref().and_then(|mf| opt_str(mf, 9).ok().flatten()),
        music_fields.as_ref().and_then(|mf| opt_str(mf, 16).ok().flatten()),
        article_fields.as_ref().and_then(|af| opt_str(af, 5).ok().flatten()),
        article_fields.as_ref().and_then(|af| opt_str(af, 14).ok().flatten()),
        broadcast_fields.as_ref().and_then(|bf| opt_str(bf, 4).ok().flatten()),
        finder_fields.as_ref().and_then(|ff| opt_str(ff, 5).ok().flatten()),
        finder_fields.as_ref().and_then(|ff| opt_str(ff, 12).ok().flatten()),
        author_info_head,
    ]);

    let direct_item_url = non_empty_http_url(opt_str(it, 24).ok().flatten());
    let audio_url = first_non_empty_url([
        music_fields.as_ref().and_then(|mf| opt_str(mf, 3).ok().flatten()),
        article_fields.as_ref().and_then(|af| opt_str(af, 2).ok().flatten()),
        broadcast_fields.as_ref().and_then(|bf| opt_str(bf, 1).ok().flatten()),
        direct_item_url.clone().filter(|u| looks_like_direct_audio_url(u)),
    ]);

    let web_url = first_non_empty_url([
        music_fields.as_ref().and_then(|mf| opt_str(mf, 5).ok().flatten()),
        article_fields.as_ref().and_then(|af| opt_str(af, 1).ok().flatten()),
        direct_item_url,
    ]);

    let duration_ms = opt_u32(it, 16)
        .ok()
        .flatten()
        .filter(|&d| d > 0)
        .or_else(|| music_fields.as_ref().and_then(|mf| opt_u32(mf, 15).ok().flatten()).filter(|&d| d > 0))
        .or_else(|| article_fields.as_ref().and_then(|af| opt_u32(af, 13).ok().flatten()).filter(|&d| d > 0))
        .or_else(|| broadcast_fields.as_ref().and_then(|bf| opt_u32(bf, 6).ok().flatten()).filter(|&d| d > 0))
        .or_else(|| finder_fields.as_ref().and_then(|ff| opt_u32(ff, 6).ok().flatten()).filter(|&d| d > 0))
        .unwrap_or(0);

    let unplayable_toast = music_fields
        .as_ref()
        .and_then(|mf| opt_str(mf, 69).ok().flatten())
        .filter(|s| !s.trim().is_empty());
    let is_playable = opt_u32(it, 12).ok().flatten() != Some(0)
        && music_fields.as_ref().and_then(|mf| opt_u32(mf, 18).ok().flatten()) != Some(0)
        && unplayable_toast.is_none();

    let item_rec_meta = ting_recommend_friend_meta(p::optional_data(it, 3).ok().flatten());
    let from_desc = p::optional_data(it, 11)
        .ok()
        .flatten()
        .and_then(|fb| p::decode(fb).ok())
        .and_then(|ff| opt_str(&ff, 1).ok().flatten())
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());

    let mut track = TingTrackItem {
        listen_id,
        title: if title.is_empty() { "未命名音频".into() } else { title },
        author,
        cover_url,
        audio_url,
        web_url,
        duration_ms,
        category_id: opt_str(it, 7).ok().flatten().filter(|s| !s.is_empty()),
        item_type: opt_u32(it, 2).ok().flatten().unwrap_or(0),
        is_liked: opt_u32(it, 10).ok().flatten().unwrap_or(0) != 0,
        is_playable,
        source_desc: from_desc,
        friend_nickname: None,
        friend_avatar_url: None,
        friend_username: None,
        friend_is_like: None,
        music_story_abstract: None,
        music_story_url: None,
        friend_comment: None,
        public_time_wording: None,
        section_name: None,
        recommend_users_count: None,
    };
    apply_recommend_meta(&mut track, &item_rec_meta);
    Some(track)
}

fn decode_ting_tracks(fields: &[p::Field]) -> Vec<TingTrackItem> {
    let mut tracks = Vec::new();
    // DiscoverResponse.lines = tag 3 (MMListenDiscoverLine: items = tag 4);
    // CategoryFeedResponse.lines = tag 2 (MMListenCategoryFeedLine: items = tag 2)
    for line_bytes in repeated_bytes(fields, 3)
        .into_iter()
        .chain(repeated_bytes(fields, 2).into_iter())
    {
        if let Ok(lf) = p::decode(line_bytes) {
            for item_bytes in repeated_bytes(&lf, 4)
                .into_iter()
                .chain(repeated_bytes(&lf, 2).into_iter())
            {
                if let Ok(it) = p::decode(item_bytes) {
                    if let Ok(Some(single)) = p::optional_data(&it, 101) {
                        if let Ok(sf) = p::decode(single) {
                            if let Some(track) = decode_mm_listen_item(&sf) {
                                tracks.push(track);
                                continue;
                            }
                        }
                    }
                    let mut pushed_top = false;
                    for top_bytes in repeated_bytes(&it, 104) {
                        if let Ok(tf) = p::decode(top_bytes) {
                            if let Some(track) = decode_mm_listen_item(&tf) {
                                tracks.push(track);
                                pushed_top = true;
                            }
                        }
                    }
                    if pushed_top {
                        continue;
                    }
                    let has_music = p::optional_data(&it, 106).ok().flatten().is_some();
                    let has_discover_wrapper = p::optional_data(&it, 103).ok().flatten().is_some()
                        || p::optional_data(&it, 6).ok().flatten().is_some()
                        || p::optional_data(&it, 13)
                            .ok()
                            .flatten()
                            .is_some_and(|b| !matches!(decode_jump_info(b), (None, None)));
                    let has_clean_title = opt_str(&it, 13)
                        .ok()
                        .flatten()
                        .is_some_and(|s| !s.is_empty() && !s.chars().any(|c| c.is_control()));
                    let has_article = p::optional_data(&it, 102).ok().flatten().is_some();
                    if has_music || (!has_discover_wrapper && (has_clean_title || has_article)) {
                        if let Some(track) = decode_mm_listen_item(&it) {
                            tracks.push(track);
                        }
                    }
                }
            }
        }
    }
    tracks
}

fn decode_discover_response(
    f: &[p::Field],
) -> (
    Vec<TingSectionItem>,
    Vec<TingTrackItem>,
    Vec<TingCategoryItem>,
    bool,
    Option<String>,
) {
    let mut sections = Vec::new();
    let mut all_tracks = Vec::new();
    let mut all_categories = Vec::new();

    for (line_idx, line_bytes) in repeated_bytes(f, 25)
        .into_iter()
        .chain(repeated_bytes(f, 3).into_iter())
        .enumerate()
    {
        let Ok(lf) = p::decode(line_bytes) else {
            continue;
        };
        let line_id = opt_str(&lf, 1)
            .ok()
            .flatten()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("line_{line_idx}"));
        let line_title = opt_str(&lf, 3).ok().flatten().unwrap_or_default();
        let line_sub = opt_str(&lf, 9).ok().flatten().unwrap_or_default();
        let mut cards = Vec::new();
        let mut line_tracks = Vec::new();

        for (item_idx, item_bytes) in repeated_bytes(&lf, 4).into_iter().enumerate() {
            let Ok(it) = p::decode(item_bytes) else {
                continue;
            };
            let did = opt_str(&it, 1).ok().flatten().unwrap_or_default();
            let item_type = opt_u32(&it, 2).ok().flatten().unwrap_or(0);
            let dtitle = opt_str(&it, 3).ok().flatten().unwrap_or_default();
            let dsub = opt_str(&it, 9).ok().flatten().unwrap_or_default();
            let item_rec_bytes = p::optional_data(&it, 6).ok().flatten();
            let item_rec_b64 = ting_recommend_info_b64(item_rec_bytes);
            let item_rec_meta = ting_recommend_friend_meta(item_rec_bytes);
            let item_rec_desc = item_rec_meta.source_desc.clone();
            let item_friend_avatars = item_rec_meta.avatars.clone();
            let top_ids = ting_utf8_list(&it, 12);
            let item_other_covers = repeated_http_urls(&it, 11, 4);
            let (_, author_head) = p::optional_data(&it, 5)
                .ok()
                .flatten()
                .map(decode_user_info)
                .unwrap_or((None, None));
            let dcover = first_non_empty_url([
                opt_str(&it, 4).ok().flatten(),
                first_repeated_url(&it, 11),
                author_head,
            ]);

            let mut preview_tracks = Vec::new();
            for top_bytes in repeated_bytes(&it, 104) {
                if let Ok(tf) = p::decode(top_bytes) {
                    if let Some(mut track) = decode_mm_listen_item(&tf) {
                        apply_recommend_meta(&mut track, &item_rec_meta);
                        preview_tracks.push(track);
                    }
                }
            }
            let (jump_cid, jump_track) = p::optional_data(&it, 13)
                .ok()
                .flatten()
                .map(decode_jump_info)
                .unwrap_or((None, None));
            if preview_tracks.is_empty() {
                if let Some(mut jt) = jump_track {
                    apply_recommend_meta(&mut jt, &item_rec_meta);
                    preview_tracks.push(jt);
                }
            }

            // Case A: single playable track (101=singleInfo)
            if let Ok(Some(single)) = p::optional_data(&it, 101) {
                if let Ok(sf) = p::decode(single) {
                    if let Some(mut track) = decode_mm_listen_item(&sf) {
                        if track.cover_url.is_none() {
                            track.cover_url = dcover.clone();
                        }
                        apply_recommend_meta(&mut track, &item_rec_meta);
                        if !all_tracks.iter().any(|t: &TingTrackItem| t.listen_id == track.listen_id) {
                            all_tracks.push(track.clone());
                        }
                        line_tracks.push(track);
                        continue;
                    }
                }
            }

            // Case B: categoryInfo (103) or subCategoryInfo (102)
            let cat_opt = p::optional_data(&it, 103)
                .ok()
                .flatten()
                .and_then(|cb| p::decode(cb).ok())
                .and_then(|cf| decode_mm_listen_category_item(&cf))
                .or_else(|| {
                    p::optional_data(&it, 102)
                        .ok()
                        .flatten()
                        .and_then(|cb| p::decode(cb).ok())
                        .and_then(|cf| decode_mm_listen_sub_category_item(&cf))
                });
            if let Some(mut cat) = cat_opt {
                if cat.category_id.is_empty() {
                    if let Some(jcid) = jump_cid.as_ref().filter(|s| !s.is_empty()) {
                        cat.category_id = jcid.clone();
                    } else if !did.is_empty() {
                        cat.category_id = did.clone();
                    }
                }
                if cat.jump_category_id.is_none() {
                    if let Some(jcid) = jump_cid.as_ref().filter(|s| !s.is_empty() && *s != &cat.category_id) {
                        cat.jump_category_id = Some(jcid.clone());
                    }
                }
                if cat.cover_url.is_none() {
                    cat.cover_url = dcover.clone();
                }
                if cat.other_covers.is_empty() && !item_other_covers.is_empty() {
                    cat.other_covers = item_other_covers.clone();
                }
                if cat.friend_avatars.is_empty() && !item_friend_avatars.is_empty() {
                    cat.friend_avatars = item_friend_avatars.clone();
                }
                if !top_ids.is_empty() {
                    cat.top_listen_ids = top_ids.clone();
                } else if cat.top_listen_ids.is_empty() && !preview_tracks.is_empty() {
                    cat.top_listen_ids = preview_tracks
                        .iter()
                        .map(|t| t.listen_id.trim())
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                        .collect();
                }
                if cat.recommend_info_base64.is_none()
                    || (recommend_info_has_server_ctx(item_rec_bytes)
                        && !recommend_info_has_server_ctx(
                            cat.recommend_info_base64
                                .as_deref()
                                .and_then(|b64| STANDARD.decode(b64).ok())
                                .as_deref(),
                        ))
                {
                    if let Some(ref b64) = item_rec_b64 {
                        cat.recommend_info_base64 = Some(b64.clone());
                    }
                }
                if cat.recommend_desc.is_none() {
                    cat.recommend_desc = item_rec_desc.clone();
                }
                if cat.sub_title.is_empty() && !dsub.is_empty() && dsub != cat.name {
                    cat.sub_title = dsub.clone();
                }
                if !cat.category_id.is_empty()
                    && !all_categories.iter().any(|c: &TingCategoryItem| c.category_id == cat.category_id)
                {
                    all_categories.push(cat.clone());
                }
                let card_id = format!("{line_id}_{}_{}", item_idx, cat.category_id);
                let mut card = card_from_category(&cat, card_id, preview_tracks);
                card.discover_line_id = Some(line_id.clone());
                card.discover_id = (!did.is_empty()).then(|| did.clone());
                cards.push(card);
                continue;
            }

            // Case C / D: Card item without embedded categoryInfo (e.g. jumpInfo.simplePlaylistInfo, topListenItems, discoverId)
            let eff_cid = jump_cid
                .clone()
                .filter(|s| !s.is_empty())
                .or_else(|| (!did.is_empty()).then_some(did.clone()));
            let fallback_title = if !dtitle.is_empty() {
                dtitle
            } else if let Some(ref c) = eff_cid {
                c.clone()
            } else {
                continue;
            };
            let clean_sub = if dsub != fallback_title { dsub } else { String::new() };
            let card_cover = dcover.or_else(|| preview_tracks.iter().find_map(|t| t.cover_url.clone()));
            let cid = eff_cid;
            let jump_cid_opt = jump_cid.filter(|j| !j.is_empty() && cid.as_deref() != Some(j.as_str()));
            if let Some(ref cat_id) = cid {
                if !all_categories.iter().any(|c| c.category_id == *cat_id) {
                    all_categories.push(TingCategoryItem {
                        category_id: cat_id.clone(),
                        name: fallback_title.clone(),
                        sub_title: clean_sub.clone(),
                        cover_url: card_cover.clone(),
                        item_count: preview_tracks.len() as u32,
                        category_type: item_type,
                        is_liked: false,
                        recommend_info_base64: item_rec_b64.clone(),
                        top_listen_ids: top_ids.clone(),
                        list_type: 0,
                        recommend_desc: item_rec_desc.clone(),
                        other_covers: item_other_covers.clone(),
                        friend_avatars: item_friend_avatars.clone(),
                        jump_category_id: jump_cid_opt.clone(),
                        discover_line_id: Some(line_id.clone()),
                        discover_id: (!did.is_empty()).then(|| did.clone()),
                    });
                }
            }
            cards.push(TingCardItem {
                card_id: format!("{line_id}_{item_idx}_{did}"),
                category_id: cid,
                listen_id: None,
                title: fallback_title,
                sub_title: clean_sub,
                cover_url: card_cover,
                card_type: item_type,
                item_count: preview_tracks.len() as u32,
                is_liked: false,
                preview_tracks,
                recommend_info_base64: item_rec_b64,
                top_listen_ids: top_ids,
                list_type: 0,
                recommend_desc: item_rec_desc,
                other_covers: item_other_covers,
                friend_avatars: item_friend_avatars,
                jump_category_id: jump_cid_opt,
                discover_line_id: Some(line_id.clone()),
                discover_id: (!did.is_empty()).then(|| did.clone()),
            });
        }

        if !cards.is_empty() || !line_tracks.is_empty() {
            sections.push(TingSectionItem {
                section_id: line_id,
                title: if line_title.is_empty() { "推荐内容".into() } else { line_title },
                sub_title: line_sub,
                cards,
                tracks: line_tracks,
            });
        }
    }

    let has_more = opt_u32(f, 5).ok().flatten().unwrap_or(0) != 0;
    let session_buffer_base64 = opt_bytes(f, 4)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));

    (sections, all_tracks, all_categories, has_more, session_buffer_base64)
}

fn decode_user_page_response(f: &[p::Field]) -> (Vec<TingSectionItem>, Vec<TingCategoryItem>) {
    let mut sections = Vec::new();
    let mut categories = Vec::new();
    for (idx, sec_bytes) in repeated_bytes(f, 3)
        .into_iter()
        .chain(repeated_bytes(f, 4).into_iter())
        .enumerate()
    {
        let Ok(sf) = p::decode(sec_bytes) else {
            continue;
        };
        let title = opt_str(&sf, 1)
            .ok()
            .flatten()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "我的音频".into());
        let sec_cid = opt_str(&sf, 4).ok().flatten().unwrap_or_default();
        let mut cards = Vec::new();
        for (cidx, cb) in repeated_bytes(&sf, 2).into_iter().enumerate() {
            if let Ok(cf) = p::decode(cb) {
                if let Some(cat) = decode_mm_listen_category_item(&cf) {
                    if !cat.category_id.is_empty()
                        && !categories.iter().any(|c: &TingCategoryItem| c.category_id == cat.category_id)
                    {
                        categories.push(cat.clone());
                    }
                    cards.push(card_from_category(
                        &cat,
                        format!("user_{idx}_{cidx}_{}", cat.category_id),
                        Vec::new(),
                    ));
                }
            }
        }
        if !cards.is_empty() || !sec_cid.is_empty() {
            sections.push(TingSectionItem {
                section_id: if sec_cid.is_empty() {
                    format!("user_sec_{idx}")
                } else {
                    sec_cid
                },
                title,
                sub_title: String::new(),
                cards,
                tracks: Vec::new(),
            });
        }
    }
    (sections, categories)
}

fn decode_feed_response(f: &[p::Field]) -> (Vec<TingTrackItem>, bool, Option<String>) {
    let mut tracks = Vec::new();
    for ib in repeated_bytes(f, 3) {
        if let Ok(it) = p::decode(ib) {
            if let Some(track) = decode_mm_listen_item(&it) {
                push_unique_track(&mut tracks, track);
            }
        }
    }
    // MMListenFeedResponse.cards (tag 4): MMListenCard { 1=cardId, 2=category, 3=repeated items }
    for cb in repeated_bytes(f, 4) {
        if let Ok(cf) = p::decode(cb) {
            for ib in repeated_bytes(&cf, 3) {
                if let Ok(it) = p::decode(ib) {
                    if let Some(track) = decode_mm_listen_item(&it) {
                        push_unique_track(&mut tracks, track);
                    }
                }
            }
        }
    }
    let has_more = opt_u32(f, 5).ok().flatten().unwrap_or(0) != 0;
    let session_buffer_base64 = opt_bytes(f, 2)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    (tracks, has_more, session_buffer_base64)
}

fn decode_category_feed_response(
    f: &[p::Field],
    requested_cid: &str,
) -> (
    Vec<TingTrackItem>,
    Vec<String>,
    Vec<TingCardItem>,
    bool,
    Option<String>,
) {
    let mut tracks: Vec<TingTrackItem> = Vec::new();
    let mut pending_ids: Vec<String> = Vec::new();
    let mut sub_cards = Vec::new();
    let mut has_more = false;
    let mut session_buf = None;
    for (lidx, lb) in repeated_bytes(f, 2).into_iter().enumerate() {
        if let Ok(lf) = p::decode(lb) {
            if opt_u32(&lf, 3).ok().flatten().unwrap_or(0) != 0 {
                has_more = true;
            }
            if session_buf.is_none() {
                if let Ok(Some(b)) = opt_bytes(&lf, 4) {
                    if !b.is_empty() {
                        session_buf = Some(STANDARD.encode(b));
                    }
                }
            }
            for (iidx, ib) in repeated_bytes(&lf, 2).into_iter().enumerate() {
                let Ok(it) = p::decode(ib) else { continue };
                let rec_meta = ting_recommend_friend_meta(p::optional_data(&it, 6).ok().flatten());
                if let Ok(Some(single)) = p::optional_data(&it, 101) {
                    if let Ok(sf) = p::decode(single) {
                        if let Some(mut track) = decode_mm_listen_item(&sf) {
                            apply_recommend_meta(&mut track, &rec_meta);
                            push_unique_track(&mut tracks, track);
                        }
                    }
                }
                for top_bytes in repeated_bytes(&it, 104) {
                    if let Ok(tf) = p::decode(top_bytes) {
                        if let Some(mut track) = decode_mm_listen_item(&tf) {
                            apply_recommend_meta(&mut track, &rec_meta);
                            push_unique_track(&mut tracks, track);
                        }
                    }
                }
                for tid in ting_utf8_list(&it, 12) {
                    if !tracks.iter().any(|t| t.listen_id == tid)
                        && !pending_ids.iter().any(|id| id == &tid)
                    {
                        pending_ids.push(tid);
                    }
                }
                if let Ok(Some(jb)) = p::optional_data(&it, 13) {
                    if let (_, Some(mut jt)) = decode_jump_info(jb) {
                        apply_recommend_meta(&mut jt, &rec_meta);
                        push_unique_track(&mut tracks, jt);
                    }
                }
                let cat_opt = p::optional_data(&it, 103)
                    .ok()
                    .flatten()
                    .and_then(|cb| p::decode(cb).ok())
                    .and_then(|cf| decode_mm_listen_category_item(&cf))
                    .or_else(|| {
                        p::optional_data(&it, 102)
                            .ok()
                            .flatten()
                            .and_then(|cb| p::decode(cb).ok())
                            .and_then(|cf| decode_mm_listen_sub_category_item(&cf))
                    });
                if let Some(cat) = cat_opt {
                    if !cat.category_id.is_empty()
                        && cat.category_id != requested_cid
                        && !sub_cards.iter().any(|c: &TingCardItem| c.category_id.as_deref() == Some(&cat.category_id))
                    {
                        sub_cards.push(card_from_category(
                            &cat,
                            format!("catfeed_{lidx}_{iidx}_{}", cat.category_id),
                            Vec::new(),
                        ));
                    }
                }
            }
        }
    }
    if tracks.is_empty() {
        tracks = decode_ting_tracks(f);
    }
    (tracks, pending_ids, sub_cards, has_more, session_buf)
}

fn decode_category_list_response(
    f: &[p::Field],
    requested_cid: &str,
) -> (
    Vec<TingCategoryItem>,
    Vec<TingSectionItem>,
    Vec<String>,
    bool,
    Option<String>,
) {
    let mut categories: Vec<TingCategoryItem> = Vec::new();
    let mut jump_listen_ids: Vec<String> = Vec::new();
    for rb in repeated_bytes(f, 2) {
        let Ok(rf) = p::decode(rb) else { continue };
        if let Ok(Some(jlid)) = opt_str(&rf, 3) {
            let jlid = jlid.trim();
            if !jlid.is_empty() && !jump_listen_ids.iter().any(|x| x == jlid) {
                jump_listen_ids.push(jlid.to_owned());
            }
        }
        let row_sub = opt_str(&rf, 5).ok().flatten().filter(|s| !s.trim().is_empty());
        let row_rec = opt_str(&rf, 7).ok().flatten().filter(|s| !s.trim().is_empty());
        let parsed = decode_mm_listen_category_item(&rf).or_else(|| {
            for tag in [1u32, 2, 3] {
                if let Ok(Some(cb)) = p::optional_data(&rf, tag) {
                    if let Ok(cf) = p::decode(cb) {
                        if let Some(mut cat) = decode_mm_listen_category_item(&cf) {
                            if cat.sub_title.is_empty() {
                                if let Some(ref s) = row_sub {
                                    cat.sub_title = s.clone();
                                }
                            }
                            if cat.recommend_desc.is_none() {
                                cat.recommend_desc = row_rec.clone();
                            }
                            return Some(cat);
                        }
                    }
                }
            }
            None
        });
        if let Some(cat) = parsed {
            if !cat.category_id.is_empty()
                && cat.category_id != requested_cid
                && !categories.iter().any(|c| c.category_id == cat.category_id)
            {
                categories.push(cat);
            }
        }
    }
    let cards: Vec<TingCardItem> = categories
        .iter()
        .enumerate()
        .map(|(i, c)| card_from_category(c, format!("catlist_{i}_{}", c.category_id), Vec::new()))
        .collect();
    let sections = if cards.is_empty() {
        Vec::new()
    } else {
        vec![TingSectionItem {
            section_id: "category_list".into(),
            title: "歌单内容".into(),
            sub_title: String::new(),
            cards,
            tracks: Vec::new(),
        }]
    };
    let has_more = opt_u32(f, 4).ok().flatten().unwrap_or(0) != 0;
    let next_buf = opt_bytes(f, 6)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    (categories, sections, jump_listen_ids, has_more, next_buf)
}

fn decode_categories_response(
    f: &[p::Field],
    requested_cid: &str,
) -> (Vec<TingCategoryItem>, Vec<TingSectionItem>, bool) {
    let mut categories: Vec<TingCategoryItem> = Vec::new();
    for cb in repeated_bytes(f, 3) {
        if let Ok(cf) = p::decode(cb) {
            if let Some(cat) = decode_mm_listen_category_item(&cf) {
                if cat.category_id.is_empty()
                    || (!requested_cid.is_empty() && cat.category_id == requested_cid)
                    || categories.iter().any(|c| c.category_id == cat.category_id)
                {
                    continue;
                }
                categories.push(cat);
            }
        }
    }
    // 102/103/104 are the user's global shortcuts (liked/history/albums), not children.
    if requested_cid.is_empty() {
        for tag in [102u32, 103, 104] {
            if let Ok(Some(cb)) = p::optional_data(f, tag) {
                if let Ok(cf) = p::decode(cb) {
                    if let Some(cat) = decode_mm_listen_category_item(&cf) {
                        if !cat.category_id.is_empty()
                            && !categories.iter().any(|c| c.category_id == cat.category_id)
                        {
                            categories.push(cat);
                        }
                    }
                }
            }
        }
    }
    let cards: Vec<TingCardItem> = categories
        .iter()
        .enumerate()
        .map(|(i, c)| card_from_category(c, format!("cat_{i}_{}", c.category_id), Vec::new()))
        .collect();
    let sections = if cards.is_empty() {
        Vec::new()
    } else {
        vec![TingSectionItem {
            section_id: "categories".into(),
            title: "分类列表".into(),
            sub_title: String::new(),
            cards,
            tracks: Vec::new(),
        }]
    };
    let has_more = opt_u32(f, 6).ok().flatten().unwrap_or(0) != 0;
    (categories, sections, has_more)
}

fn decode_play_response(f: &[p::Field], listen_id: &str) -> TingPlayInfo {
    let direct_url = non_empty_http_url(opt_str(f, 2).ok().flatten());
    let mut list_url = None;
    for pb in repeated_bytes(f, 6) {
        if let Ok(pf) = p::decode(pb) {
            let enc = opt_str(&pf, 3).ok().flatten().unwrap_or_default();
            if enc.is_empty() {
                if let Some(u) = non_empty_http_url(opt_str(&pf, 1).ok().flatten()) {
                    list_url = Some(u);
                    break;
                }
            }
        }
    }
    let mut tts_url = None;
    let mut tts_dur = 0u32;
    for tb in repeated_bytes(f, 12) {
        if let Ok(tf) = p::decode(tb) {
            if let Some(u) = non_empty_http_url(opt_str(&tf, 1).ok().flatten()) {
                tts_url = Some(u);
                tts_dur = opt_u32(&tf, 3).ok().flatten().unwrap_or(0);
                break;
            }
        }
    }

    TingPlayInfo {
        listen_id: listen_id.to_owned(),
        play_url: direct_url.or(list_url).or(tts_url),
        expire_time: opt_u32(f, 3).ok().flatten().unwrap_or(0),
        is_try: opt_u32(f, 4).ok().flatten().unwrap_or(0) != 0,
        is_limit_free: opt_u32(f, 9).ok().flatten().unwrap_or(0) != 0,
        is_no_copyright: opt_u32(f, 17).ok().flatten().unwrap_or(0) != 0,
        unplayable_msg: opt_str(f, 11).ok().flatten().filter(|s| !s.trim().is_empty()),
        try_wording: opt_str(f, 13).ok().flatten().filter(|s| !s.trim().is_empty()),
        duration_ms: tts_dur,
        tts_text: None,
    }
}

fn decode_search_bucket(
    bucket_bytes: &[u8],
    default_title: &str,
    bucket_id: &str,
    is_track_bucket: bool,
    all_tracks: &mut Vec<TingTrackItem>,
    all_categories: &mut Vec<TingCategoryItem>,
    sections: &mut Vec<TingSectionItem>,
) {
    let Ok(bf) = p::decode(bucket_bytes) else {
        return;
    };
    let title = opt_str(&bf, 3)
        .ok()
        .flatten()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| default_title.to_owned());
    let mut sec_tracks = Vec::new();
    let mut sec_cards = Vec::new();

    for rb in repeated_bytes(&bf, 2) {
        let Ok(rf) = p::decode(rb) else {
            continue;
        };
        let rtitle = opt_str(&rf, 1).ok().flatten().unwrap_or_default();
        let rsub = opt_str(&rf, 2).ok().flatten().unwrap_or_default();
        if let Ok(Some(ib)) = p::optional_data(&rf, 5) {
            if let Ok(it) = p::decode(ib) {
                if let Some(mut track) = decode_mm_listen_item(&it) {
                    if track.title == "未命名音频" && !rtitle.is_empty() {
                        track.title = rtitle.clone();
                    }
                    if track.author.is_empty() && !rsub.is_empty() {
                        track.author = rsub.clone();
                    }
                    if !all_tracks.iter().any(|t| t.listen_id == track.listen_id) {
                        all_tracks.push(track.clone());
                    }
                    sec_tracks.push(track);
                }
            }
        }
        if let Ok(Some(cb)) = p::optional_data(&rf, 6) {
            if let Ok(cf) = p::decode(cb) {
                if let Some(mut cat) = decode_mm_listen_category_item(&cf) {
                    if cat.sub_title.is_empty() && !rsub.is_empty() && rsub != cat.name {
                        cat.sub_title = rsub.clone();
                    }
                    if !cat.category_id.is_empty()
                        && !all_categories.iter().any(|c| c.category_id == cat.category_id)
                    {
                        all_categories.push(cat.clone());
                    }
                    let idx = sec_cards.len();
                    sec_cards.push(card_from_category(
                        &cat,
                        format!("{bucket_id}_{idx}_{}", cat.category_id),
                        Vec::new(),
                    ));
                }
            }
        }
    }

    for ib in repeated_bytes(&bf, 1) {
        let Ok(it) = p::decode(ib) else {
            continue;
        };
        if is_track_bucket {
            if let Some(track) = decode_mm_listen_item(&it) {
                if !sec_tracks.iter().any(|t| t.listen_id == track.listen_id) {
                    if !all_tracks.iter().any(|t| t.listen_id == track.listen_id) {
                        all_tracks.push(track.clone());
                    }
                    sec_tracks.push(track);
                }
            }
        } else if let Some(cat) = decode_mm_listen_category_item(&it) {
            if !sec_cards.iter().any(|c| c.category_id.as_deref() == Some(&cat.category_id)) {
                if !cat.category_id.is_empty()
                    && !all_categories.iter().any(|c| c.category_id == cat.category_id)
                {
                    all_categories.push(cat.clone());
                }
                let idx = sec_cards.len();
                sec_cards.push(card_from_category(
                    &cat,
                    format!("{bucket_id}_raw_{idx}_{}", cat.category_id),
                    Vec::new(),
                ));
            }
        }
    }

    if !sec_tracks.is_empty() || !sec_cards.is_empty() {
        sections.push(TingSectionItem {
            section_id: bucket_id.to_owned(),
            title,
            sub_title: String::new(),
            cards: sec_cards,
            tracks: sec_tracks,
        });
    }
}

fn decode_search_response(
    f: &[p::Field],
) -> (
    Vec<TingSectionItem>,
    Vec<TingTrackItem>,
    Vec<TingCategoryItem>,
    bool,
    Option<String>,
) {
    let mut sections = Vec::new();
    let mut tracks = Vec::new();
    let mut categories = Vec::new();

    for (tag, title, id, is_track) in [
        (2u32, "单曲", "search_music", true),
        (3u32, "歌手", "search_singer", false),
        (7u32, "歌单", "search_playlist", false),
        (4u32, "专辑", "search_album", false),
        (5u32, "音频", "search_nonmusic", true),
        (6u32, "公众号", "search_mpuser", false),
    ] {
        if let Ok(Some(b)) = p::optional_data(f, tag) {
            decode_search_bucket(b, title, id, is_track, &mut tracks, &mut categories, &mut sections);
        }
    }

    for (lidx, lb) in repeated_bytes(f, 8).into_iter().enumerate() {
        let Ok(lf) = p::decode(lb) else {
            continue;
        };
        let line_title = opt_str(&lf, 102).ok().flatten().unwrap_or_default();
        for (tag, fallback_title, is_track) in [
            (2u32, "单曲", true),
            (3u32, "歌手", false),
            (7u32, "歌单", false),
            (4u32, "专辑", false),
            (5u32, "音频", true),
            (6u32, "公众号", false),
        ] {
            if let Ok(Some(b)) = p::optional_data(&lf, tag) {
                let heading = if line_title.is_empty() { fallback_title } else { &line_title };
                decode_search_bucket(
                    b,
                    heading,
                    &format!("search_line_{lidx}_{tag}"),
                    is_track,
                    &mut tracks,
                    &mut categories,
                    &mut sections,
                );
            }
        }
    }

    let has_more = opt_u32(f, 100).ok().flatten().unwrap_or(0) != 0;
    let session_buffer_base64 = opt_bytes(f, 50)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    (sections, tracks, categories, has_more, session_buffer_base64)
}

fn empty_ting_reply() -> TingReply {
    TingReply {
        tracks: Vec::new(),
        categories: Vec::new(),
        sections: Vec::new(),
        lyric: None,
        liked: None,
        subscribed: None,
        added_to_playlist: None,
        play_info: None,
        has_more: false,
        session_buffer_base64: None,
        toast_message: None,
        replace_recommend_info_base64: None,
        canonical_category_id: None,
        translate_lyric: None,
        suggestions: Vec::new(),
        like_count: None,
        friend_like_count: None,
        comment_count: None,
        share_count: None,
        friend_like_avatars: Vec::new(),
        featured_comments: Vec::new(),
        user_config: None,
        sync_items: Vec::new(),
        sync_buffer_base64: None,
    }
}

pub fn decode_ting_user_config_msg(fields: &[p::Field]) -> TingUserConfig {
    TingUserConfig {
        is_personalized_recommend: opt_u32(fields, 1).ok().flatten().unwrap_or(0) != 0,
        is_auto_play_relate_video: opt_u32(fields, 2).ok().flatten().unwrap_or(0) != 0,
        is_show_in_dropdown: opt_u32(fields, 3).ok().flatten().unwrap_or(0) != 0,
        use_sq_url_in_mobile_network: opt_u32(fields, 4).ok().flatten().unwrap_or(0) != 0,
        is_shared_listen_radio_visible_to_friend: opt_u32(fields, 13).ok().flatten().unwrap_or(0) != 0,
    }
}

pub fn encode_ting_user_config_msg(cfg: &TingUserConfig) -> Result<Vec<u8>> {
    p::message(&[
        boolean(1, cfg.is_personalized_recommend),
        boolean(2, cfg.is_auto_play_relate_video),
        boolean(3, cfg.is_show_in_dropdown),
        boolean(4, cfg.use_sq_url_in_mobile_network),
        boolean(13, cfg.is_shared_listen_radio_visible_to_friend),
    ])
}

fn decode_ting_sync_item(fields: &[p::Field]) -> Option<TingSyncItem> {
    let sync_id = opt_str(fields, 1).ok().flatten().unwrap_or_default();
    let item_type = opt_u32(fields, 2).ok().flatten().unwrap_or(0);
    let title = opt_str(fields, 3).ok().flatten().unwrap_or_default();
    let desc = opt_str(fields, 4).ok().flatten().unwrap_or_default();
    let sub_title = opt_str(fields, 7).ok().flatten().unwrap_or_default();
    let (listen_id, category_id) = p::optional_data(fields, 8)
        .ok()
        .flatten()
        .and_then(|jb| p::decode(jb).ok())
        .map(|jf| {
            let lid = opt_str(&jf, 2).ok().flatten().filter(|s| !s.is_empty());
            let cid = p::optional_data(&jf, 3)
                .ok()
                .flatten()
                .and_then(|cb| p::decode(cb).ok())
                .and_then(|cf| opt_str(&cf, 1).ok().flatten())
                .filter(|s| !s.is_empty());
            (lid, cid)
        })
        .unwrap_or((None, None));
    if title.is_empty() && desc.is_empty() && sub_title.is_empty() && listen_id.is_none() {
        return None;
    }
    Some(TingSyncItem {
        sync_id,
        item_type,
        title,
        sub_title,
        desc,
        listen_id,
        category_id,
    })
}

pub fn decode_ting_sync_response(f: &[p::Field]) -> (Vec<TingSyncItem>, Option<String>) {
    let mut items = Vec::new();
    for tag in [2u32, 5, 6, 9, 10] {
        if let Ok(Some(raw_item)) = p::optional_data(f, tag) {
            if let Ok(df) = p::decode(raw_item) {
                if let Some(it) = decode_ting_sync_item(&df) {
                    if !items.iter().any(|x: &TingSyncItem| x.sync_id == it.sync_id && x.title == it.title) {
                        items.push(it);
                    }
                }
            }
        }
    }
    let buf = opt_bytes(f, 4)
        .ok()
        .flatten()
        .filter(|b| !b.is_empty())
        .or_else(|| opt_bytes(f, 7).ok().flatten().filter(|b| !b.is_empty()))
        .map(|b| STANDARD.encode(b));
    (items, buf)
}

fn encode_ting_search_fields(
    query: &str,
    search_type: u32,
    session_buf: Option<&[u8]>,
    now_ms: u128,
) -> Result<Vec<Vec<u8>>> {
    // MMListenSearchRequest.type starts at 1 (1=综合, 2=单曲, 3=歌手, 4=专辑, 5=音频, 6=公众号, 7=歌单).
    // Sending type=0 causes mmlistenappsvr to reject with ret=-200008.
    let valid_type = if (1..=13).contains(&search_type) {
        search_type
    } else {
        1
    };
    let opts = p::message(&[boolean(14, true)])?;
    let music_base = p::message(&[p::bytes(3, &opts)])?;
    let session_id = format!("ting_search_{now_ms}");
    let request_id = format!("ting_req_{now_ms}");
    let mut out = vec![
        p::uint(2, valid_type as u64),
        p::bytes(3, query.as_bytes()),
        p::uint(4, 0),
        p::uint(5, 15),
        p::uint(6, 1),
        boolean(7, false),
        p::bytes(9, session_id.as_bytes()),
        p::bytes(100, request_id.as_bytes()),
        p::bytes(1001, &music_base),
    ];
    if let Some(b) = session_buf {
        out.push(p::bytes(8, b));
    }
    Ok(out)
}

async fn call_ting_raw<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    cgi: u16,
    path: &'static str,
    build_fields: impl Fn(&AccountState, bool) -> Result<Vec<Vec<u8>>> + Send + Sync,
    before_submit: F,
) -> Result<Vec<p::Field>> {
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            let mut fields = vec![p::bytes(1, &base_req_for(state, ios)?)];
            fields.extend(build_fields(state, ios)?);
            Ok((cgi, Cow::Borrowed(path), p::message(&fields)?))
        },
        |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "ting_response_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            Ok(f)
        },
        before_submit,
    )
    .await
}

async fn fetch_ting_feed_id_list_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    target_cid: &str,
    session_buf: Option<&[u8]>,
    top_listen_ids: &[String],
    rec_bytes: Option<&[u8]>,
    music_base: &[u8],
    audio_base: &[u8],
    with_load_item_req: bool,
    load_scene: Option<u64>,
    with_audio_base: bool,
    load_simple_info: bool,
    before_submit: &F,
) -> Result<DecodedIdListResponse> {
    let lir_a = if with_load_item_req {
        Some(p::message(&[p::uint(1, 1)])?)
    } else {
        None
    };
    let cid_req = target_cid.to_owned();
    let sb_a = session_buf.map(|b| b.to_vec());
    let top_a = top_listen_ids.to_vec();
    let rec_a = rec_bytes.map(|b| b.to_vec());
    let mb_a = music_base.to_vec();
    let ab_a = audio_base.to_vec();
    let ff = call_ting_raw(
        rpc,
        TING_FEED_ID_LIST_CGI,
        TING_FEED_ID_LIST_PATH,
        move |_, _| {
            let mut out = vec![
                p::bytes(2, cid_req.as_bytes()),
                p::uint(4, 30),
                boolean(7, true),
                boolean(10, load_simple_info),
                p::bytes(18, &mb_a),
            ];
            if with_audio_base {
                out.push(p::bytes(19, &ab_a));
            }
            if let Some(ref lir) = lir_a {
                out.push(p::bytes(12, lir));
            }
            if let Some(scene_val) = load_scene {
                out.push(p::uint(16, scene_val));
            }
            if let Some(ref b) = sb_a {
                out.push(p::bytes(3, b));
            }
            for id in &top_a {
                out.push(p::bytes(5, id.as_bytes()));
            }
            if let Some(ref r) = rec_a {
                out.push(p::bytes(6, r));
            }
            Ok(out)
        },
        before_submit,
    )
    .await?;
    let mut decoded = decode_idlist_response(&ff);
    if !decoded.pending.is_empty() {
        let ids: Vec<String> = decoded.pending.iter().map(|p| p.listen_id.clone()).collect();
        let hydrated = hydrate_ting_listen_ids_guarded(
            rpc,
            &ids,
            target_cid,
            rec_bytes,
            before_submit,
        )
        .await;
        for pend in decoded.pending.drain(..) {
            let mut track_opt = hydrated
                .iter()
                .find(|t| t.listen_id == pend.listen_id)
                .cloned()
                .or(pend.simple_fallback);
            if let Some(ref mut t) = track_opt {
                apply_recommend_meta(t, &pend.meta);
                push_unique_track(&mut decoded.tracks, t.clone());
            }
        }
    }
    Ok(decoded)
}

pub async fn ting_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    input: TingActionInput<'_>,
    before_submit: F,
) -> Result<TingReply> {
    let op = input.op.trim();
    let lid = input.listen_id.unwrap_or("").trim().to_owned();
    let cid = input.category_id.unwrap_or("").trim().to_owned();
    let query = input.query.unwrap_or("").trim().to_owned();
    let session_buf = match input.session_buffer_base64 {
        Some(b64) if !b64.trim().is_empty() => Some(STANDARD.decode(b64.trim())?),
        _ => None,
    };

    match op {
        "discover" | "audio_discover" => {
            let is_audio = op == "audio_discover";
            let (cgi, path) = if is_audio {
                (TING_AUDIO_DISCOVER_CGI, TING_AUDIO_DISCOVER_PATH)
            } else {
                (TING_DISCOVER_CGI, TING_DISCOVER_PATH)
            };
            let sb = session_buf.clone();
            let primary_res = call_ting_raw(
                rpc,
                cgi,
                path,
                move |_, _| {
                    let mut out = vec![
                        p::uint(3, 12),
                        p::uint(4, 1),
                        p::uint(8, 12),
                        p::uint(10, 1),
                    ];
                    if let Some(ref b) = sb {
                        out.push(p::bytes(2, b));
                    }
                    if is_audio {
                        let audio_base = p::message(&[p::uint(1, 1)])?;
                        out.push(p::bytes(24, &audio_base));
                    } else {
                        out.push(p::bytes(23, &ting_music_base_request()?));
                    }
                    Ok(out)
                },
                &before_submit,
            )
            .await;

            let (mut sections, mut tracks, mut categories, mut has_more, mut next_buf) = match primary_res {
                Ok(f) => decode_discover_response(&f),
                Err(e) => {
                    if !is_audio {
                        return Err(e);
                    }
                    (Vec::new(), Vec::new(), Vec::new(), false, None)
                }
            };
            if is_audio && sections.is_empty() && tracks.is_empty() {
                let sb2 = session_buf.clone();
                let df = call_ting_raw(
                    rpc,
                    TING_DISCOVER_CGI,
                    TING_DISCOVER_PATH,
                    move |_, _| {
                        let audio_base = p::message(&[p::uint(1, 1)])?;
                        let mut out = vec![
                            p::uint(3, 12),
                            p::uint(4, 1),
                            p::uint(8, 12),
                            p::uint(10, 2),
                            p::uint(16, 1),
                            p::bytes(24, &audio_base),
                        ];
                        if let Some(ref b) = sb2 {
                            out.push(p::bytes(2, b));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await?;
                (sections, tracks, categories, has_more, next_buf) = decode_discover_response(&df);
            }
            let mut reply = empty_ting_reply();
            reply.sections = sections;
            reply.tracks = tracks;
            reply.categories = categories;
            reply.has_more = has_more;
            reply.session_buffer_base64 = next_buf;
            Ok(reply)
        }
        "user_page" => {
            let music_base = ting_music_base_request()?;
            let mb_u = music_base.clone();
            let f = call_ting_raw(
                rpc,
                TING_USER_PAGE_CGI,
                TING_USER_PAGE_PATH,
                move |_, _| Ok(vec![p::uint(2, 1), p::bytes(3, &mb_u)]),
                &before_submit,
            )
            .await?;
            let (mut sections, mut categories) = decode_user_page_response(&f);
            if let Ok(af) = call_ting_raw(
                rpc,
                TING_AUDIO_USER_PAGE_CGI,
                TING_AUDIO_USER_PAGE_PATH,
                move |_, _| Ok(vec![p::uint(2, 1), p::bytes(3, &music_base)]),
                before_submit,
            )
            .await
            {
                let (audio_sections, audio_cats) = decode_user_page_response(&af);
                for sec in audio_sections {
                    if !sections.iter().any(|s| s.title == sec.title && s.section_id == sec.section_id) {
                        sections.push(sec);
                    }
                }
                for cat in audio_cats {
                    if !categories.iter().any(|c| c.category_id == cat.category_id) {
                        categories.push(cat);
                    }
                }
            }
            let mut reply = empty_ting_reply();
            reply.sections = sections;
            reply.categories = categories;
            Ok(reply)
        }
        "categories" => {
            if !cid.is_empty() {
                let cid_req = cid.clone();
                let sb = session_buf.clone();
                let f = call_ting_raw(
                    rpc,
                    TING_CATEGORIES_CGI,
                    TING_CATEGORIES_PATH,
                    move |_, _| {
                        let mut out = vec![
                            p::uint(3, 0),
                            p::bytes(4, cid_req.as_bytes()),
                            p::uint(5, 0),
                            p::uint(6, 30),
                        ];
                        if let Some(ref b) = sb {
                            out.push(p::bytes(7, b));
                        }
                        Ok(out)
                    },
                    before_submit,
                )
                .await?;
                let (categories, sections, has_more) = decode_categories_response(&f, &cid);
                let mut reply = empty_ting_reply();
                reply.categories = categories;
                reply.sections = sections;
                reply.has_more = has_more;
                Ok(reply)
            } else {
                // listencategories (6264) rejects empty categoryId with ret=-200008; load user_page/discover instead.
                let f = call_ting_raw(
                    rpc,
                    TING_USER_PAGE_CGI,
                    TING_USER_PAGE_PATH,
                    |_, _| Ok(vec![p::uint(2, 1)]),
                    &before_submit,
                )
                .await;
                if let Ok(uf) = f {
                    let (sections, categories) = decode_user_page_response(&uf);
                    if !categories.is_empty() || !sections.is_empty() {
                        let mut reply = empty_ting_reply();
                        reply.sections = sections;
                        reply.categories = categories;
                        return Ok(reply);
                    }
                }
                let df = call_ting_raw(
                    rpc,
                    TING_DISCOVER_CGI,
                    TING_DISCOVER_PATH,
                    |_, _| Ok(vec![p::uint(3, 10), p::uint(4, 1), p::uint(8, 10), p::uint(10, 1)]),
                    before_submit,
                )
                .await?;
                let (sections, tracks, categories, has_more, next_buf) = decode_discover_response(&df);
                let mut reply = empty_ting_reply();
                reply.sections = sections;
                reply.tracks = tracks;
                reply.categories = categories;
                reply.has_more = has_more;
                reply.session_buffer_base64 = next_buf;
                Ok(reply)
            }
        }
        "category_feed" => {
            ensure!(!cid.is_empty() || !lid.is_empty() || !input.top_listen_ids.is_empty(), "missing_category_id");
            let rec_bytes: Option<Vec<u8>> = input
                .recommend_info_base64
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .and_then(|b64| STANDARD.decode(b64).ok());
            let (
                rec_jump_cid,
                rec_audio_cid,
                _rec_session_buf,
                rec_recommend_buf,
                music_global_ctx,
                rec_cookie,
            ) = rec_bytes
                .as_deref()
                .and_then(|b| p::decode(b).ok())
                .map(|rf| {
                    (
                        opt_str(&rf, 6).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()),
                        opt_str(&rf, 36).ok().flatten().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()),
                        opt_bytes(&rf, 11).ok().flatten().filter(|x| !x.is_empty()).map(|x| x.to_vec()),
                        opt_bytes(&rf, 5).ok().flatten().filter(|x| !x.is_empty()).map(|x| x.to_vec()),
                        opt_bytes(&rf, 30).ok().flatten().filter(|x| !x.is_empty()).map(|x| x.to_vec()),
                        opt_bytes(&rf, 52).ok().flatten().filter(|x| !x.is_empty()).map(|x| x.to_vec()),
                    )
                })
                .unwrap_or((None, None, None, None, None, None));
            let music_base = ting_music_base_request_with_ctx(music_global_ctx.as_deref())?;
            let audio_base = p::message(&[p::uint(1, 1)])?;
            let has_rec_ctx = recommend_info_has_server_ctx(rec_bytes.as_deref());
            let mut candidate_cids: Vec<String> = Vec::new();
            let jump_input_cid = input
                .jump_category_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            let cid_is_wrapper = cid.is_empty()
                || input.discover_id.is_some_and(|did| did.trim() == cid)
                || cid.starts_with("discover_");
            let ordered_cands = if cid_is_wrapper {
                [rec_jump_cid.clone(), jump_input_cid.clone(), rec_audio_cid.clone(), Some(cid.clone())]
            } else {
                [Some(cid.clone()), jump_input_cid.clone(), rec_jump_cid.clone(), rec_audio_cid.clone()]
            };
            for cand in ordered_cands.into_iter().flatten() {
                if !cand.is_empty() && !candidate_cids.contains(&cand) {
                    candidate_cids.push(cand);
                }
            }
            let mut server_toast: Option<String> = None;
            let mut collected_sub_cards: Vec<TingCardItem> = Vec::new();

            // Pass 1: MMListenFeedIdListRequest (CGI 8657) across candidate categoryIds + follow replaceRecommendInfo.
            // When card carries server recommendInfo context, always preserve ctxRecommendInfo on Pass 1 so we don't accidentally pull unrelated generic tracks.
            let mut pass1_plans: Vec<(bool, Option<u64>, bool, bool, bool)> = vec![
                (false, None, false, true, true),
                (true, Some(1u64), false, true, true),
                (false, None, false, true, false),
                (true, Some(0u64), true, true, false),
            ];
            if !has_rec_ctx {
                pass1_plans.push((false, Some(1u64), false, false, false));
            }
            for cand_cid in &candidate_cids {
                for &(with_load_opts, load_scene, with_audio, use_rec_and_simple, use_top_ids) in &pass1_plans {
                    let rec_opt = use_rec_and_simple.then_some(rec_bytes.as_deref()).flatten();
                    let top_ids_arg: &[String] = if use_top_ids { input.top_listen_ids } else { &[] };
                    let Ok(mut dec) = fetch_ting_feed_id_list_guarded(
                        rpc,
                        cand_cid,
                        session_buf.as_deref(),
                        top_ids_arg,
                        rec_opt,
                        &music_base,
                        &audio_base,
                        with_load_opts,
                        load_scene,
                        with_audio,
                        use_rec_and_simple,
                        &before_submit,
                    )
                    .await
                    else {
                        continue;
                    };
                    if server_toast.is_none() {
                        server_toast = dec.toast_message.clone();
                    }
                    let need_jump_follow = dec.tracks.is_empty()
                        || (dec.replace_jump_cid.as_ref().is_some_and(|j| j != cand_cid)
                            && dec.tracks.iter().all(|t| t.friend_nickname.is_none() && t.source_desc.is_none()));
                    if need_jump_follow {
                        if let Some(jump_cid) = dec.replace_jump_cid.clone().filter(|j| j != cand_cid) {
                            let next_rec = dec
                                .replace_recommend_info_base64
                                .as_deref()
                                .and_then(|b64| STANDARD.decode(b64).ok());
                            if let Ok(jdec) = fetch_ting_feed_id_list_guarded(
                                rpc,
                                &jump_cid,
                                session_buf.as_deref(),
                                &[],
                                next_rec.as_deref().or(rec_bytes.as_deref()),
                                &music_base,
                                &audio_base,
                                false,
                                None,
                                false,
                                true,
                                &before_submit,
                            )
                            .await
                            {
                                if !jdec.tracks.is_empty() {
                                    dec = jdec;
                                }
                            }
                        }
                    }
                    if !dec.tracks.is_empty() {
                        let mut reply = empty_ting_reply();
                        reply.tracks = dec.tracks;
                        reply.has_more = dec.has_more;
                        reply.session_buffer_base64 = dec.session_buffer_base64;
                        reply.toast_message = dec.toast_message.or(server_toast);
                        reply.replace_recommend_info_base64 = dec.replace_recommend_info_base64;
                        reply.canonical_category_id = dec.canonical_category_id;
                        return Ok(reply);
                    }
                }
            }

            // Pass 1.5: MMListenDiscoverItemRequest (CGI 8541) to refresh stale card recommendInfo / categoryId / items.
            if session_buf.is_none() {
                if let (Some(dlid), Some(did)) = (
                    input.discover_line_id.map(str::trim).filter(|s| !s.is_empty()),
                    input.discover_id.map(str::trim).filter(|s| !s.is_empty()),
                ) {
                    let dlid_owned = dlid.to_owned();
                    let did_owned = did.to_owned();
                    let rec_di = rec_bytes.clone();
                    let mb_di = music_base.clone();
                    if let Ok(df) = call_ting_raw(
                        rpc,
                        TING_DISCOVER_ITEM_CGI,
                        TING_DISCOVER_ITEM_PATH,
                        move |_, _| {
                            let mut ctx_fields = vec![
                                p::bytes(1, dlid_owned.as_bytes()),
                                p::bytes(2, did_owned.as_bytes()),
                            ];
                            if let Some(ref r) = rec_di {
                                ctx_fields.push(p::bytes(3, r));
                            }
                            let ctx = p::message(&ctx_fields)?;
                            Ok(vec![p::bytes(2, &ctx), p::bytes(5, &mb_di)])
                        },
                        &before_submit,
                    )
                    .await
                    {
                        let mut di_tracks: Vec<TingTrackItem> = Vec::new();
                        let mut di_pending: Vec<(String, TingRecommendMeta)> = Vec::new();
                        let mut refreshed_cid: Option<String> = None;
                        let mut refreshed_rec: Option<Vec<u8>> = None;
                        for ib in repeated_bytes(&df, 2) {
                            let Ok(it) = p::decode(ib) else { continue };
                            let item_rec = p::optional_data(&it, 6).ok().flatten();
                            let item_meta = ting_recommend_friend_meta(item_rec);
                            if refreshed_rec.is_none() {
                                refreshed_rec = item_rec.filter(|b| !b.is_empty()).map(|b| b.to_vec());
                            }
                            if let Ok(Some(single)) = p::optional_data(&it, 101) {
                                if let Ok(sf) = p::decode(single) {
                                    if let Some(mut track) = decode_mm_listen_item(&sf) {
                                        apply_recommend_meta(&mut track, &item_meta);
                                        push_unique_track(&mut di_tracks, track);
                                    }
                                }
                            }
                            for tb in repeated_bytes(&it, 104) {
                                if let Ok(tf) = p::decode(tb) {
                                    if let Some(mut track) = decode_mm_listen_item(&tf) {
                                        apply_recommend_meta(&mut track, &item_meta);
                                        push_unique_track(&mut di_tracks, track);
                                    }
                                }
                            }
                            for tid in ting_utf8_list(&it, 12) {
                                if !di_tracks.iter().any(|t| t.listen_id == tid)
                                    && !di_pending.iter().any(|(id, _)| id == &tid)
                                {
                                    di_pending.push((tid, item_meta.clone()));
                                }
                            }
                            if refreshed_cid.is_none() {
                                if let Ok(Some(cb)) = p::optional_data(&it, 103) {
                                    if let Ok(cf) = p::decode(cb) {
                                        if let Some(cat) = decode_mm_listen_category_item(&cf) {
                                            if !cat.category_id.is_empty() {
                                                refreshed_cid = Some(cat.category_id);
                                            }
                                            if refreshed_rec.is_none() {
                                                refreshed_rec = cat
                                                    .recommend_info_base64
                                                    .as_deref()
                                                    .and_then(|b64| STANDARD.decode(b64).ok());
                                            }
                                        }
                                    }
                                }
                            }
                            if refreshed_cid.is_none() {
                                if let Ok(Some(jb)) = p::optional_data(&it, 13) {
                                    if let (Some(jcid), _) = decode_jump_info(jb) {
                                        refreshed_cid = Some(jcid);
                                    }
                                }
                            }
                        }
                        if let Some(ref new_cid) = refreshed_cid {
                            if let Ok(rdec) = fetch_ting_feed_id_list_guarded(
                                rpc,
                                new_cid,
                                None,
                                &[],
                                refreshed_rec.as_deref(),
                                &music_base,
                                &audio_base,
                                false,
                                None,
                                false,
                                true,
                                &before_submit,
                            )
                            .await
                            {
                                if !rdec.tracks.is_empty() {
                                    let mut reply = empty_ting_reply();
                                    reply.tracks = rdec.tracks;
                                    reply.has_more = rdec.has_more;
                                    reply.session_buffer_base64 = rdec.session_buffer_base64;
                                    reply.toast_message = rdec.toast_message.or(server_toast);
                                    reply.replace_recommend_info_base64 = rdec
                                        .replace_recommend_info_base64
                                        .or_else(|| refreshed_rec.as_deref().map(|b| STANDARD.encode(b)));
                                    reply.canonical_category_id = rdec.canonical_category_id.or(refreshed_cid);
                                    return Ok(reply);
                                }
                            }
                        }
                        if !di_pending.is_empty() && di_tracks.is_empty() {
                            let ids: Vec<String> = di_pending.iter().map(|(id, _)| id.clone()).collect();
                            let hydrated = hydrate_ting_listen_ids_guarded(
                                rpc,
                                &ids,
                                refreshed_cid.as_deref().unwrap_or(&cid),
                                refreshed_rec.as_deref(),
                                &before_submit,
                            )
                            .await;
                            for (tid, meta) in di_pending {
                                if let Some(mut tr) = hydrated.iter().find(|t| t.listen_id == tid).cloned() {
                                    apply_recommend_meta(&mut tr, &meta);
                                    push_unique_track(&mut di_tracks, tr);
                                }
                            }
                        }
                        if !di_tracks.is_empty() {
                            let mut reply = empty_ting_reply();
                            reply.tracks = di_tracks;
                            reply.canonical_category_id = refreshed_cid;
                            reply.replace_recommend_info_base64 = refreshed_rec.as_deref().map(|b| STANDARD.encode(b));
                            return Ok(reply);
                        }
                    }
                }
            }

            // Pass 2: MMListenCategoryFeedRequest (CGI 10345) WITHOUT restricting tag 9 to own_username.
            let mut last_cat_err: Option<anyhow::Error> = None;
            for cand_cid in &candidate_cids {
                for scene in [1u64, 0u64, 2u64] {
                    let cid_cat = cand_cid.clone();
                    let lid_cat = lid.clone();
                    let sb_cat = session_buf.clone();
                    let rec_cat = rec_bytes.clone();
                    let mb_cat = music_base.clone();
                    let ab_cat = audio_base.clone();
                    let ck_cat = rec_cookie.clone();
                    match call_ting_raw(
                        rpc,
                        TING_CATEGORY_FEED_CGI,
                        TING_CATEGORY_FEED_PATH,
                        move |_, _| {
                            let mut out = vec![
                                p::uint(2, scene),
                                p::bytes(1001, &mb_cat),
                                p::bytes(1002, &ab_cat),
                            ];
                            if scene > 0 {
                                out.push(p::uint(7, scene));
                            }
                            if let Some(ref r) = rec_cat {
                                out.push(p::bytes(6, r));
                            }
                            if let Some(ref b) = sb_cat {
                                out.push(p::bytes(3, b));
                            }
                            if !lid_cat.is_empty() {
                                out.push(p::bytes(4, lid_cat.as_bytes()));
                            }
                            if !cid_cat.is_empty() {
                                out.push(p::bytes(5, cid_cat.as_bytes()));
                            }
                            if let Some(ref ck) = ck_cat {
                                out.push(p::bytes(10, ck));
                            }
                            Ok(out)
                        },
                        &before_submit,
                    )
                    .await
                    {
                        Ok(cf) => {
                            let (mut tracks, pending_ids, sub_cards, has_more, next_buf) =
                                decode_category_feed_response(&cf, cand_cid);
                            if !pending_ids.is_empty() && tracks.is_empty() {
                                let hydrated = hydrate_ting_listen_ids_guarded(
                                    rpc,
                                    &pending_ids,
                                    cand_cid,
                                    rec_bytes.as_deref(),
                                    &before_submit,
                                )
                                .await;
                                for t in hydrated {
                                    push_unique_track(&mut tracks, t);
                                }
                            }
                            if !tracks.is_empty() {
                                let mut reply = empty_ting_reply();
                                reply.tracks = tracks;
                                reply.has_more = has_more;
                                reply.session_buffer_base64 = next_buf;
                                return Ok(reply);
                            }
                            if !sub_cards.is_empty() && collected_sub_cards.is_empty() {
                                collected_sub_cards = sub_cards;
                            }
                        }
                        Err(err) => {
                            last_cat_err = Some(err);
                        }
                    }
                }
            }

            // Pass 3 (removed): Do not call TING_DISCOVER_PATH (CGI 11780) here so generic Discover Home sections never leak into category feeds.

            // Pass 4: MMListenFeedMixedListRequest (CGI 10812).
            if !cid.is_empty() {
                let cid_b = cid.clone();
                let sb_b = session_buf.clone();
                let rec_b = rec_bytes.clone();
                let ab_b = audio_base.clone();
                if let Ok(mf) = call_ting_raw(
                    rpc,
                    TING_FEED_MIXED_LIST_CGI,
                    TING_FEED_MIXED_LIST_PATH,
                    move |_, _| {
                        let mut out = vec![
                            p::bytes(2, cid_b.as_bytes()),
                            p::uint(10, 30),
                            p::bytes(9, &ab_b),
                        ];
                        if let Some(ref b) = sb_b {
                            out.push(p::bytes(3, b));
                        }
                        if let Some(ref r) = rec_b {
                            out.push(p::bytes(4, r));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await
                {
                    let (mut tracks, pending_ids, has_more, next_buf) = decode_mixed_list_response(&mf);
                    if !pending_ids.is_empty() {
                        let hydrated = hydrate_ting_listen_ids_guarded(
                            rpc,
                            &pending_ids,
                            &cid,
                            rec_bytes.as_deref(),
                            &before_submit,
                        )
                        .await;
                        for t in hydrated {
                            push_unique_track(&mut tracks, t);
                        }
                    }
                    if !tracks.is_empty() {
                        let mut reply = empty_ting_reply();
                        reply.tracks = tracks;
                        reply.has_more = has_more;
                        reply.session_buffer_base64 = next_buf;
                        return Ok(reply);
                    }
                }
            }

            // Pass 5: Legacy MMListenFeedRequest (CGI 6493).
            for scene in [1u64, 0u64] {
                let cid_feed = cid.clone();
                let lid_feed = lid.clone();
                let sb_feed = session_buf.clone();
                let rbuf = rec_recommend_buf.clone();
                let top_ids = input.top_listen_ids.to_vec();
                let feed_res = call_ting_raw(
                    rpc,
                    TING_FEED_CGI,
                    TING_FEED_PATH,
                    move |_, _| {
                        let mut out = vec![
                            boolean(5, true),
                            p::uint(6, 20),
                            p::uint(8, 10),
                            p::uint(18, scene),
                        ];
                        if let Some(ref b) = sb_feed {
                            out.push(p::bytes(3, b));
                        }
                        if !cid_feed.is_empty() {
                            out.push(p::bytes(4, cid_feed.as_bytes()));
                        }
                        for tid in &top_ids {
                            out.push(p::bytes(15, tid.as_bytes()));
                        }
                        if let Some(ref rb) = rbuf {
                            out.push(p::bytes(16, rb));
                        }
                        if !lid_feed.is_empty() {
                            out.push(p::bytes(17, lid_feed.as_bytes()));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await;

                if let Ok(ff) = feed_res {
                    let (tracks, has_more, next_buf) = decode_feed_response(&ff);
                    if !tracks.is_empty() {
                        let mut reply = empty_ting_reply();
                        reply.tracks = tracks;
                        reply.has_more = has_more;
                        reply.session_buffer_base64 = next_buf;
                        return Ok(reply);
                    }
                }
            }

            // Pass 6: Hydrate top_listen_ids via listenitem (CGI 8167).
            if !input.top_listen_ids.is_empty() {
                let rec_ref = rec_bytes.as_deref();
                let hydrated = hydrate_ting_listen_ids_guarded(
                    rpc,
                    input.top_listen_ids,
                    &cid,
                    rec_ref,
                    &before_submit,
                )
                .await;
                if !hydrated.is_empty() {
                    let mut reply = empty_ting_reply();
                    reply.tracks = hydrated;
                    return Ok(reply);
                }
            }

            // Pass 7: Sub-cards collected from category_feed lines.
            if !collected_sub_cards.is_empty() {
                let mut reply = empty_ting_reply();
                reply.sections = vec![TingSectionItem {
                    section_id: "category_feed_cards".into(),
                    title: "子分类".into(),
                    sub_title: String::new(),
                    cards: collected_sub_cards,
                    tracks: Vec::new(),
                }];
                return Ok(reply);
            }

            // Pass 8: MMListenCategoryListRequest (CGI 22787) trying type in [1, 0, 2] + hydrating jump_listen_ids.
            for list_type_try in [1u64, 0u64, 2u64] {
                let cid_list = cid.clone();
                let rec_list = rec_bytes.clone();
                let mb_list = music_base.clone();
                if let Ok(clf) = call_ting_raw(
                    rpc,
                    TING_CATEGORY_LIST_CGI,
                    TING_CATEGORY_LIST_PATH,
                    move |_, _| {
                        let mut out = vec![
                            p::uint(5, list_type_try),
                            p::bytes(6, cid_list.as_bytes()),
                            p::bytes(7, &mb_list),
                        ];
                        if let Some(ref r) = rec_list {
                            out.push(p::bytes(4, r));
                        }
                        Ok(out)
                    },
                    &before_submit,
                )
                .await
                {
                    let (categories, sections, jump_listen_ids, has_more, next_buf) =
                        decode_category_list_response(&clf, &cid);
                    let mut tracks = Vec::new();
                    if !jump_listen_ids.is_empty() {
                        tracks = hydrate_ting_listen_ids_guarded(
                            rpc,
                            &jump_listen_ids,
                            &cid,
                            rec_bytes.as_deref(),
                            &before_submit,
                        )
                        .await;
                    }
                    if !tracks.is_empty() || !categories.is_empty() || !sections.is_empty() {
                        let mut reply = empty_ting_reply();
                        reply.tracks = tracks;
                        reply.categories = categories;
                        reply.sections = sections;
                        reply.has_more = has_more;
                        reply.session_buffer_base64 = next_buf;
                        return Ok(reply);
                    }
                }
            }

            // Pass 9: Fallback to listencategories (CGI 6264).
            let cid_sub = cid.clone();
            let rec_sub = rec_bytes.clone();
            let mb_sub = music_base;
            let ab_sub = audio_base;
            match call_ting_raw(
                rpc,
                TING_CATEGORIES_CGI,
                TING_CATEGORIES_PATH,
                move |_, _| {
                    let mut out = vec![
                        p::uint(3, 0),
                        p::bytes(4, cid_sub.as_bytes()),
                        p::uint(5, 0),
                        p::uint(6, 30),
                        p::bytes(10, &ab_sub),
                        p::bytes(11, &mb_sub),
                    ];
                    if let Some(ref r) = rec_sub {
                        out.push(p::bytes(9, r));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await
            {
                Ok(sf) => {
                    let (categories, sections, has_more) = decode_categories_response(&sf, &cid);
                    let mut reply = empty_ting_reply();
                    reply.categories = categories;
                    reply.sections = sections;
                    reply.has_more = has_more;
                    reply.toast_message = server_toast;
                    Ok(reply)
                }
                Err(err) => Err(last_cat_err.unwrap_or(err)),
            }
        }
        "play" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let ctx = encode_listen_ctx(
                &lid,
                input.item_type,
                input.title,
                input.author,
                input.web_url,
            )?;
            let lid_play = lid.clone();
            let ctx_play = ctx.clone();
            let play_res = call_ting_raw(
                rpc,
                TING_PLAY_CGI,
                TING_PLAY_PATH,
                move |_, _| {
                    Ok(vec![
                        p::bytes(2, lid_play.as_bytes()),
                        boolean(4, false),
                        p::uint(5, 1),
                        p::bytes(6, &ctx_play),
                        boolean(7, false),
                        boolean(8, false),
                    ])
                },
                &before_submit,
            )
            .await;
            let (mut info, play_err) = match play_res {
                Ok(f) => (decode_play_response(&f, &lid), None),
                Err(e) => (decode_play_response(&[], &lid), Some(e)),
            };

            if info.play_url.is_none() && !info.is_no_copyright {
                let lid_info = lid.clone();
                let ctx_info = ctx.clone();
                if let Ok(tf) = call_ting_raw(
                    rpc,
                    TING_AUDIO_TTS_INFO_CGI,
                    TING_AUDIO_TTS_INFO_PATH,
                    move |_, _| {
                        Ok(vec![
                            p::bytes(2, lid_info.as_bytes()),
                            p::bytes(5, &ctx_info),
                            p::uint(9, 1),
                        ])
                    },
                    &before_submit,
                )
                .await
                {
                    if let Some(u) = non_empty_http_url(opt_str(&tf, 6).ok().flatten()) {
                        info.play_url = Some(u);
                    }
                    let mut texts = Vec::new();
                    for sb in repeated_bytes(&tf, 3) {
                        if let Ok(sf) = p::decode(sb) {
                            if info.play_url.is_none() {
                                if let Some(u) = non_empty_http_url(opt_str(&sf, 3).ok().flatten()) {
                                    info.play_url = Some(u);
                                }
                            }
                            if let Some(t) = opt_str(&sf, 4).ok().flatten().filter(|s| !s.trim().is_empty()) {
                                texts.push(t);
                            }
                        }
                    }
                    if !texts.is_empty() && info.tts_text.is_none() {
                        info.tts_text = Some(texts.join("\n"));
                    }
                }
            }

            if info.play_url.is_none() && !info.is_no_copyright {
                let lid_tts = lid.clone();
                let ctx_tts = ctx.clone();
                if let Ok(tf) = call_ting_raw(
                    rpc,
                    TING_TTS_PLAY_CGI,
                    TING_TTS_PLAY_PATH,
                    move |_, _| {
                        Ok(vec![
                            p::bytes(2, lid_tts.as_bytes()),
                            p::uint(3, 0),
                            p::bytes(5, &ctx_tts),
                            boolean(6, false),
                            p::uint(12, 10),
                        ])
                    },
                    &before_submit,
                )
                .await
                {
                    let mut texts = Vec::new();
                    for sb in repeated_bytes(&tf, 2) {
                        if let Ok(sf) = p::decode(sb) {
                            if info.play_url.is_none() {
                                if let Some(u) = non_empty_http_url(opt_str(&sf, 3).ok().flatten()) {
                                    info.play_url = Some(u);
                                    info.duration_ms = opt_u32(&sf, 2).ok().flatten().unwrap_or(0);
                                }
                            }
                            if let Some(t) = opt_str(&sf, 4).ok().flatten().filter(|s| !s.trim().is_empty()) {
                                texts.push(t);
                            }
                        }
                    }
                    if !texts.is_empty() {
                        info.tts_text = Some(texts.join("\n"));
                    }
                }
            }

            if info.play_url.is_none() && !info.is_no_copyright {
                let lid_item = lid.clone();
                if let Ok(itf) = call_ting_raw(
                    rpc,
                    TING_LISTEN_ITEM_CGI,
                    TING_LISTEN_ITEM_PATH,
                    move |_, _| {
                        Ok(vec![
                            p::bytes(2, lid_item.as_bytes()),
                            p::uint(3, 0),
                            p::uint(5, 1),
                        ])
                    },
                    before_submit,
                )
                .await
                {
                    for rb in repeated_bytes(&itf, 2) {
                        if let Ok(rf) = p::decode(rb) {
                            if let Some(track) = decode_mm_listen_item(&rf) {
                                if let Some(u) = track.audio_url {
                                    info.play_url = Some(u);
                                    if info.duration_ms == 0 {
                                        info.duration_ms = track.duration_ms;
                                    }
                                    break;
                                }
                            }
                        }
                    }
                }
            }

            if info.play_url.is_none() {
                if let Some(e) = play_err {
                    return Err(e);
                }
            }

            let mut reply = empty_ting_reply();
            reply.lyric = info.tts_text.clone();
            reply.play_info = Some(info);
            Ok(reply)
        }
        "search" => {
            ensure!(!query.is_empty(), "missing_query");
            let q = query.clone();
            let search_type = input.search_type.filter(|&t| (1..=13).contains(&t)).unwrap_or(1);
            let sb = session_buf.clone();
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis())
                .unwrap_or(1);
            let f = call_ting_raw(
                rpc,
                TING_SEARCH_CGI,
                TING_SEARCH_PATH,
                move |_, _| encode_ting_search_fields(&q, search_type, sb.as_deref(), now_ms),
                before_submit,
            )
            .await?;
            let (sections, tracks, categories, has_more, next_buf) = decode_search_response(&f);
            let mut reply = empty_ting_reply();
            reply.sections = sections;
            reply.tracks = tracks;
            reply.categories = categories;
            reply.has_more = has_more;
            reply.session_buffer_base64 = next_buf;
            Ok(reply)
        }
        "lyric" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let f = call_ting_raw(
                rpc,
                TING_LYRIC_CGI,
                TING_LYRIC_PATH,
                move |_, _| {
                    let item = p::message(&[
                        p::bytes(1, lid_req.as_bytes()),
                        boolean(11, true),
                        boolean(12, true),
                    ])?;
                    Ok(vec![p::bytes(3, &item), p::uint(4, 1)])
                },
                before_submit,
            )
            .await?;
            let mut found_lyric = None;
            let mut found_trans = None;
            for ib in repeated_bytes(&f, 2) {
                if let Ok(lf) = p::decode(ib) {
                    let orig = opt_str(&lf, 3)?
                        .filter(|s| !s.trim().is_empty())
                        .or_else(|| {
                            p::optional_data(&lf, 4)
                                .ok()
                                .flatten()
                                .and_then(|tb| p::decode(tb).ok())
                                .and_then(|tf| opt_str(&tf, 4).ok().flatten())
                        });
                    let trans = opt_str(&lf, 5).ok().flatten().filter(|s| !s.trim().is_empty());
                    if found_lyric.is_none() {
                        found_lyric = orig.or_else(|| trans.clone());
                    }
                    if found_trans.is_none() {
                        found_trans = trans;
                    }
                    if found_lyric.is_some() {
                        break;
                    }
                }
            }
            let mut reply = empty_ting_reply();
            reply.lyric = found_lyric;
            reply.translate_lyric = found_trans;
            Ok(reply)
        }
        "search_sug" => {
            ensure!(!query.is_empty(), "missing_query");
            let q = query.clone();
            let stype = input.search_type.unwrap_or(1);
            let ts = wechat_protocol::wire::unix_time().unwrap_or(1);
            let sid = format!("ting_sug_{ts}");
            let req_id = format!("ting_sugr_{ts}");
            let f = call_ting_raw(
                rpc,
                TING_SEARCH_SUG_CGI,
                TING_SEARCH_SUG_PATH,
                move |_, _| {
                    Ok(vec![
                        p::uint(2, u64::from(stype)),
                        p::bytes(3, q.as_bytes()),
                        p::uint(4, 1),
                        p::bytes(6, sid.as_bytes()),
                        p::bytes(100, req_id.as_bytes()),
                    ])
                },
                before_submit,
            )
            .await?;
            let mut suggestions = Vec::new();
            for wb in repeated_bytes(&f, 2) {
                if let Ok(w) = std::str::from_utf8(wb) {
                    push_unique_str(&mut suggestions, w.to_owned(), 16);
                }
            }
            for rb in repeated_bytes(&f, 3) {
                if let Ok(rf) = p::decode(rb) {
                    if let Ok(Some(w)) = opt_str(&rf, 1).or_else(|_| opt_str(&rf, 2)) {
                        push_unique_str(&mut suggestions, w, 16);
                    }
                }
            }
            let mut reply = empty_ting_reply();
            reply.suggestions = suggestions;
            Ok(reply)
        }
        "comment_info" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let f = call_ting_raw(
                rpc,
                TING_COMMENT_INFO_CGI,
                TING_COMMENT_INFO_PATH,
                move |_, _| Ok(vec![p::bytes(2, lid_req.as_bytes()), p::uint(4, 1)]),
                before_submit,
            )
            .await?;
            let mut reply = empty_ting_reply();
            for rb in repeated_bytes(&f, 2) {
                let Ok(rf) = p::decode(rb) else { continue };
                let info_bytes = p::optional_data(&rf, 2).ok().flatten().unwrap_or(rb);
                let Ok(ci) = p::decode(info_bytes) else { continue };
                reply.liked = opt_u32(&ci, 2).ok().flatten().map(|v| v != 0);
                reply.like_count = opt_u32(&ci, 3).ok().flatten();
                reply.friend_like_count = opt_u32(&ci, 4).ok().flatten();
                reply.share_count = opt_u32(&ci, 5).ok().flatten();
                reply.comment_count = opt_u32(&ci, 7).ok().flatten();
                for ub in repeated_bytes(&ci, 10).into_iter().chain(repeated_bytes(&ci, 14)) {
                    let (_, av) = decode_user_info(ub);
                    let av_alt = av.or_else(|| {
                        p::decode(ub)
                            .ok()
                            .and_then(|uf| non_empty_http_url(opt_str(&uf, 4).ok().flatten()))
                    });
                    if let Some(url) = av_alt {
                        if !reply.friend_like_avatars.contains(&url) && reply.friend_like_avatars.len() < 5 {
                            reply.friend_like_avatars.push(url);
                        }
                    }
                }
                for cb in repeated_bytes(&ci, 11) {
                    if let Ok(cf) = p::decode(cb) {
                        let content = opt_str(&cf, 3)
                            .ok()
                            .flatten()
                            .or_else(|| opt_str(&cf, 4).ok().flatten())
                            .unwrap_or_default();
                        let nick = p::optional_data(&cf, 2)
                            .ok()
                            .flatten()
                            .and_then(|ub| decode_user_info(ub).0)
                            .unwrap_or_default();
                        let text = if !nick.is_empty() && !content.is_empty() {
                            format!("{nick}: {content}")
                        } else {
                            content
                        };
                        if !text.trim().is_empty() && reply.featured_comments.len() < 5 {
                            reply.featured_comments.push(text.trim().to_owned());
                        }
                    }
                }
                break;
            }
            Ok(reply)
        }
        "modify_listen_later" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let cid_req = if cid.is_empty() { "1024".to_owned() } else { cid.clone() };
            let cancel = input.cancel_like;
            let ctx = encode_listen_ctx(&lid_req, input.item_type, input.title, input.author, input.web_url)?;
            let mod_res = call_ting_raw(
                rpc,
                TING_AUDIO_MODIFY_FEED_LIST_CGI,
                TING_AUDIO_MODIFY_FEED_LIST_PATH,
                move |_, _| {
                    Ok(vec![
                        p::uint(3, if cancel { 2 } else { 1 }),
                        p::bytes(4, cid_req.as_bytes()),
                        p::bytes(5, lid_req.as_bytes()),
                        p::bytes(6, &ctx),
                        p::uint(7, 1),
                    ])
                },
                &before_submit,
            )
            .await;
            if mod_res.is_err() {
                let lid_fb = lid.clone();
                let _ = call_ting_raw(
                    rpc,
                    TING_ADD_TO_PLAYLIST_CGI,
                    TING_ADD_TO_PLAYLIST_PATH,
                    move |_, _| {
                        Ok(vec![
                            p::bytes(3, lid_fb.as_bytes()),
                            boolean(4, cancel),
                            p::uint(7, 1),
                            p::uint(8, 1),
                        ])
                    },
                    &before_submit,
                )
                .await?;
            }
            let mut reply = empty_ting_reply();
            reply.added_to_playlist = Some(!cancel);
            Ok(reply)
        }
        "tts" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let f = call_ting_raw(
                rpc,
                TING_TTS_CGI,
                TING_TTS_PATH,
                move |_, _| Ok(vec![p::bytes(2, lid_req.as_bytes()), p::uint(9, 1)]),
                before_submit,
            )
            .await?;
            let mut parts = Vec::new();
            for sb in repeated_bytes(&f, 3) {
                if let Ok(sf) = p::decode(sb) {
                    if let Some(t) = opt_str(&sf, 4)? {
                        parts.push(t);
                    }
                }
            }
            let mut reply = empty_ting_reply();
            reply.lyric = if !parts.is_empty() {
                Some(parts.join("\n"))
            } else {
                opt_str(&f, 6)?
            };
            Ok(reply)
        }
        "like" => {
            ensure!(!lid.is_empty() || !cid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let cid_req = cid.clone();
            let cancel = input.cancel_like;
            let _ = call_ting_raw(
                rpc,
                TING_LIKE_CGI,
                TING_LIKE_PATH,
                move |_, _| {
                    let mut out = vec![
                        boolean(3, cancel),
                        p::uint(6, if lid_req.is_empty() { 2 } else { 1 }),
                        p::uint(11, 1),
                        p::uint(12, 1),
                    ];
                    if !lid_req.is_empty() {
                        out.push(p::bytes(2, lid_req.as_bytes()));
                    }
                    if !cid_req.is_empty() {
                        out.push(p::bytes(4, cid_req.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut reply = empty_ting_reply();
            reply.liked = Some(!cancel);
            Ok(reply)
        }
        "add_to_playlist" => {
            ensure!(!lid.is_empty(), "missing_listen_id");
            let lid_req = lid.clone();
            let cid_req = cid.clone();
            let cancel = input.cancel_like;
            let _ = call_ting_raw(
                rpc,
                TING_ADD_TO_PLAYLIST_CGI,
                TING_ADD_TO_PLAYLIST_PATH,
                move |_, _| {
                    let mut out = vec![
                        p::bytes(3, lid_req.as_bytes()),
                        boolean(4, cancel),
                        p::uint(7, 1),
                        p::uint(8, 1),
                    ];
                    if !cid_req.is_empty() {
                        out.push(p::bytes(6, cid_req.as_bytes()));
                    }
                    Ok(out)
                },
                before_submit,
            )
            .await?;
            let mut reply = empty_ting_reply();
            reply.added_to_playlist = Some(!cancel);
            Ok(reply)
        }
        "subscribe" => {
            ensure!(!cid.is_empty(), "missing_category_id");
            let cid_req = cid.clone();
            let cancel = input.cancel_like;
            let _ = call_ting_raw(
                rpc,
                TING_SUBSCRIBE_CGI,
                TING_SUBSCRIBE_PATH,
                move |_, _| Ok(vec![p::bytes(2, cid_req.as_bytes()), boolean(3, cancel)]),
                before_submit,
            )
            .await?;
            let mut reply = empty_ting_reply();
            reply.subscribed = Some(!cancel);
            Ok(reply)
        }
        "sync" => {
            let sb = session_buf.clone();
            let f = match call_ting_raw(
                rpc,
                TING_SYNC_CGI,
                TING_SYNC_PATH,
                move |_, _| {
                    let mut out = vec![p::uint(4, 1)];
                    if let Some(ref b) = sb {
                        out.push(p::bytes(3, b));
                    }
                    Ok(out)
                },
                &before_submit,
            )
            .await
            {
                Ok(ok) => ok,
                Err(_) => {
                    let sb2 = session_buf.clone();
                    call_ting_raw(
                        rpc,
                        TING_NEW_SYNC_CGI,
                        TING_NEW_SYNC_PATH,
                        move |_, _| {
                            let mut out = vec![p::uint(4, 1)];
                            if let Some(ref b) = sb2 {
                                out.push(p::bytes(3, b));
                            }
                            Ok(out)
                        },
                        &before_submit,
                    )
                    .await?
                }
            };
            let (sync_items, sync_buf) = decode_ting_sync_response(&f);
            let mut reply = empty_ting_reply();
            reply.sync_items = sync_items;
            reply.sync_buffer_base64 = sync_buf;
            Ok(reply)
        }
        "get_user_config" => {
            let f = call_ting_raw(
                rpc,
                TING_GET_USER_CONFIG_CGI,
                TING_GET_USER_CONFIG_PATH,
                |_, _| Ok(Vec::new()),
                before_submit,
            )
            .await?;
            let cfg = p::optional_data(&f, 2)?
                .and_then(|b| p::decode(b).ok())
                .map(|cf| decode_ting_user_config_msg(&cf))
                .unwrap_or_default();
            let mut reply = empty_ting_reply();
            reply.user_config = Some(cfg);
            Ok(reply)
        }
        "set_user_config" => {
            let cfg = input.user_config.clone().unwrap_or_default();
            let cfg_bytes = encode_ting_user_config_msg(&cfg)?;
            let _ = call_ting_raw(
                rpc,
                TING_REPLACE_USER_CONFIG_CGI,
                TING_REPLACE_USER_CONFIG_PATH,
                move |_, _| Ok(vec![p::bytes(2, &cfg_bytes)]),
                before_submit,
            )
            .await?;
            let mut reply = empty_ting_reply();
            reply.user_config = Some(cfg);
            reply.toast_message = Some("已同步听一听设置".into());
            Ok(reply)
        }
        "recommend_next" => {
            let mut tracks: Vec<TingTrackItem> = Vec::new();
            if !cid.is_empty() {
                let cid_req = cid.clone();
                if let Ok(cf) = call_ting_raw(
                    rpc,
                    TING_CATEGORY_FEED_CGI,
                    TING_CATEGORY_FEED_PATH,
                    move |_, _| Ok(vec![p::bytes(2, cid_req.as_bytes()), p::uint(4, 20), p::uint(5, 1)]),
                    &before_submit,
                )
                .await
                {
                    let (t, _, _, _, _) = decode_category_feed_response(&cf, &cid);
                    tracks.extend(t);
                }
            }
            if tracks.is_empty() {
                let df = call_ting_raw(
                    rpc,
                    TING_DISCOVER_CGI,
                    TING_DISCOVER_PATH,
                    move |_, _| {
                        Ok(vec![
                            p::uint(3, 12),
                            p::uint(4, 1),
                            p::uint(8, 12),
                            p::uint(10, 1),
                            p::bytes(23, &ting_music_base_request()?),
                        ])
                    },
                    &before_submit,
                )
                .await?;
                let (_sections, mut disc_tracks, _, _, _) = decode_discover_response(&df);
                tracks.append(&mut disc_tracks);
            }
            if !lid.is_empty() {
                tracks.retain(|t| t.listen_id != lid);
            }
            let mut reply = empty_ting_reply();
            reply.tracks = tracks;
            Ok(reply)
        }
        "baike_tts" => {
            let q_req = if !query.is_empty() {
                query.clone()
            } else {
                input.title.unwrap_or("").trim().to_owned()
            };
            ensure!(!q_req.is_empty(), "missing_query");
            let web_url_req = input.web_url.unwrap_or("").trim().to_owned();
            let mut info = TingPlayInfo {
                listen_id: q_req.clone(),
                play_url: None,
                expire_time: 0,
                is_try: false,
                is_limit_free: false,
                is_no_copyright: false,
                unplayable_msg: None,
                try_wording: None,
                duration_ms: 0,
                tts_text: None,
            };
            for (cgi, path) in [
                (SEARCH_BAIKE_TTS_PLAY_CGI, SEARCH_BAIKE_TTS_PLAY_PATH),
                (SEARCH_BAIKE_TTS_INFO_CGI, SEARCH_BAIKE_TTS_INFO_PATH),
                (SEARCH_GET_TTS_INFO_CGI, SEARCH_GET_TTS_INFO_PATH),
            ] {
                let q_try = q_req.clone();
                let url_try = web_url_req.clone();
                if let Ok(f) = call_cgi_ios_first(
                    rpc,
                    move |state, ios| {
                        let req_json = serde_json::json!({
                            "query": q_try,
                            "title": q_try,
                            "url": url_try,
                            "scene": 20,
                        })
                        .to_string();
                        let req = p::message(&[
                            p::bytes(1, &base_req_for(state, ios)?),
                            p::bytes(2, q_try.as_bytes()),
                            p::bytes(3, req_json.as_bytes()),
                        ])?;
                        Ok((cgi, Cow::Borrowed(path), req))
                    },
                    |_, raw| Ok(p::decode(raw)?),
                    &before_submit,
                )
                .await
                {
                    for field in &f {
                        if let p::Value::Bytes(b) = &field.value {
                            if let Ok(s) = std::str::from_utf8(b) {
                                let t = s.trim();
                                if (t.starts_with("http://") || t.starts_with("https://")) && info.play_url.is_none() {
                                    info.play_url = Some(t.to_owned());
                                } else if t.starts_with('{') {
                                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(t) {
                                        if let Some(m) = v.as_object() {
                                            if info.play_url.is_none() {
                                                info.play_url = json_str_any(m, &["playUrl", "audioUrl", "ttsUrl", "url"])
                                                    .map(str::to_owned);
                                            }
                                            if info.tts_text.is_none() {
                                                info.tts_text = json_str_any(m, &["text", "ttsText", "abstract", "summary"])
                                                    .map(clean_search_html);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if info.play_url.is_some() || info.tts_text.is_some() {
                        break;
                    }
                }
            }
            let mut reply = empty_ting_reply();
            reply.lyric = info.tts_text.clone();
            reply.play_info = Some(info);
            Ok(reply)
        }
        _ => anyhow::bail!("unsupported_ting_op:{op}"),
    }
}

// ============================================================================
// 5. Finder / Channels Browsing (视频号浏览/搜索/评论/收藏)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderFeedSummary {
    pub object_id: String,
    pub nonce_id: String,
    pub username: String,
    pub nickname: String,
    pub description: String,
    pub cover_url: Option<String>,
    pub media_url: Option<String>,
    pub like_count: u32,
    pub comment_count: u32,
    #[serde(default)]
    pub decode_key: Option<String>,
    #[serde(default)]
    pub duration_secs: u32,
    #[serde(default)]
    pub fav_count: u32,
    #[serde(default)]
    pub fav_by_me: bool,
    #[serde(default)]
    pub liked_by_me: bool,
    #[serde(default)]
    pub avatar_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct FinderCreatorProfile {
    pub username: String,
    pub nickname: String,
    pub avatar_url: Option<String>,
    pub signature: String,
    pub followed: bool,
    pub fans_count: u32,
    pub feed_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderCommentEntry {
    pub comment_id: String,
    pub nickname: String,
    pub content: String,
    pub create_time: u32,
    pub like_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FinderReply {
    pub feeds: Vec<FinderFeedSummary>,
    pub comments: Vec<FinderCommentEntry>,
    pub favorited: Option<bool>,
    #[serde(default)]
    pub creator: Option<FinderCreatorProfile>,
    #[serde(default)]
    pub has_more: bool,
    #[serde(default)]
    pub last_buffer_base64: Option<String>,
    #[serde(default)]
    pub offset: u32,
}

fn decode_finder_search_pagination(fields: &[p::Field], req_offset: u32) -> Result<(u32, bool, Option<String>)> {
    let resp_offset = opt_u64(fields, 3)?.unwrap_or(0) as u32;
    let continue_flag = opt_u64(fields, 4)?.unwrap_or(0);
    let object_continue_flag = opt_u64(fields, 9)?.unwrap_or(0);
    let last_buf = p::optional_data(fields, 6)?
        .filter(|b| !b.is_empty())
        .map(|b| STANDARD.encode(b));
    let has_more = (continue_flag != 0 || object_continue_flag != 0) && (last_buf.is_some() || resp_offset > req_offset);
    Ok((resp_offset, has_more, last_buf))
}

/// Normalize Finder CDN URLs (`wxapp.tc.qq.com` -> `finder.video.qq.com`, `http` -> `https`).
pub(crate) fn normalize_finder_cdn_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Ok(mut parsed) = url::Url::parse(trimmed) else {
        return trimmed.to_owned();
    };
    if matches!(parsed.scheme(), "http" | "https") {
        if parsed.host_str() == Some("wxapp.tc.qq.com") {
            let _ = parsed.set_host(Some("finder.video.qq.com"));
        }
        let _ = parsed.set_scheme("https");
    }
    parsed.to_string()
}

/// Join a Finder CDN url with its token (`?token=` / `&token=`).
pub(crate) fn join_finder_token(base: &str, token: &str) -> String {
    let base = base.trim();
    let token = token.trim();
    if base.is_empty() {
        return String::new();
    }
    if token.is_empty() {
        return base.to_owned();
    }
    if token.starts_with('?') && base.contains('?') {
        return format!("{base}&{}", &token[1..]);
    }
    if token.starts_with('&') && !base.contains('?') {
        return format!("{base}?{}", &token[1..]);
    }
    if !token.starts_with('?') && !token.starts_with('&') && !token.starts_with('/') {
        let sep = if base.contains('?') { '&' } else { '?' };
        return format!("{base}{sep}{token}");
    }
    format!("{base}{token}")
}

pub(crate) fn encode_finder_base_req(scene: u32) -> Result<Vec<u8>> {
    let ts = wechat_protocol::wire::unix_time().unwrap_or(0);
    p::message(&[
        p::uint(1, 1),
        p::uint(2, u64::from(scene)),
        p::uint(4, 1),
        p::uint(6, u64::from(ts).saturating_mul(1_000_000).saturating_add(123)),
    ])
}

pub(crate) fn decode_finder_object(bytes: &[u8]) -> Option<FinderFeedSummary> {
    let of = p::decode(bytes).ok()?;
    let oid_v = opt_u64(&of, 1).ok().flatten().unwrap_or(0);
    // FinderObject: 1=id, 2=nickname, 3=username, 4=objectDesc, 14=likeCount, 15=commentCount, 25=objectNonceId
    let nick = clean_search_html(&opt_str(&of, 2).ok().flatten().unwrap_or_default());
    let uname = opt_str(&of, 3).ok().flatten().unwrap_or_default();
    if oid_v == 0 && nick.is_empty() {
        return None;
    }
    let mut description = String::new();
    let mut cover_url = None;
    let mut media_url = None;
    let mut decode_key: Option<String> = None;
    let mut duration_secs = 0u32;
    let mut media_entries: Vec<(u32, String, Option<String>, u32, Option<String>)> = Vec::new();
    if let Ok(Some(desc_bytes)) = p::optional_data(&of, 4) {
        if let Ok(df) = p::decode(desc_bytes) {
            description = clean_search_html(&opt_str(&df, 1).ok().flatten().unwrap_or_default());
            for mb in repeated_bytes(&df, 2) {
                if let Ok(mf) = p::decode(mb) {
                    let mtype = opt_u32(&mf, 3).ok().flatten().unwrap_or(0);
                    let raw_media = opt_str(&mf, 1)
                        .ok()
                        .flatten()
                        .filter(|s| !s.trim().is_empty())
                        .map(|base| {
                            let tok = opt_str(&mf, 13).ok().flatten().unwrap_or_default();
                            normalize_finder_cdn_url(&join_finder_token(&base, &tok))
                        })
                        .or_else(|| {
                            opt_str(&mf, 23)
                                .ok()
                                .flatten()
                                .filter(|s| !s.trim().is_empty())
                                .map(|base| {
                                    let tok = opt_str(&mf, 29).ok().flatten().unwrap_or_default();
                                    normalize_finder_cdn_url(&join_finder_token(&base, &tok))
                                })
                        });
                    let dkey = opt_str(&mf, 12)
                        .ok()
                        .flatten()
                        .map(|s| s.trim().to_owned())
                        .filter(|s| !s.is_empty() && s != "0");
                    let dur = opt_u32(&mf, 4).ok().flatten().unwrap_or(0);
                    let entry_cover = opt_str(&mf, 11)
                        .ok()
                        .flatten()
                        .filter(|s| !s.trim().is_empty())
                        .map(|c| {
                            let tok = opt_str(&mf, 15).ok().flatten().unwrap_or_default();
                            normalize_finder_cdn_url(&join_finder_token(&c, &tok))
                        })
                        .or_else(|| {
                            opt_str(&mf, 2).ok().flatten().filter(|s| !s.trim().is_empty()).map(|c| {
                                let tok = opt_str(&mf, 14).ok().flatten().unwrap_or_default();
                                normalize_finder_cdn_url(&join_finder_token(&c, &tok))
                            })
                        })
                        .or_else(|| {
                            opt_str(&mf, 30).ok().flatten().filter(|s| !s.trim().is_empty()).map(|c| {
                                let tok = opt_str(&mf, 31).ok().flatten().unwrap_or_default();
                                normalize_finder_cdn_url(&join_finder_token(&c, &tok))
                            })
                        })
                        .or_else(|| {
                            opt_str(&mf, 21).ok().flatten().filter(|s| !s.trim().is_empty()).map(|c| {
                                let tok = opt_str(&mf, 22).ok().flatten().unwrap_or_default();
                                normalize_finder_cdn_url(&join_finder_token(&c, &tok))
                            })
                        });
                    if cover_url.is_none() {
                        cover_url = entry_cover.clone();
                    }
                    if let Some(murl) = raw_media {
                        media_entries.push((mtype, murl, dkey, dur, entry_cover));
                    }
                }
            }
        }
    }
    if let Some((_, murl, dkey, dur, mcov)) = media_entries
        .iter()
        .find(|(mt, _, _, _, _)| *mt == 4)
        .or_else(|| media_entries.first())
    {
        media_url = Some(murl.clone());
        decode_key = dkey.clone();
        duration_secs = *dur;
        if cover_url.is_none() {
            cover_url = mcov.clone();
        }
    }
    Some(FinderFeedSummary {
        object_id: oid_v.to_string(),
        nonce_id: opt_str(&of, 25).ok().flatten().unwrap_or_default(),
        username: uname,
        nickname: nick,
        description,
        cover_url,
        media_url,
        like_count: opt_u32(&of, 14).ok().flatten().unwrap_or(0),
        comment_count: opt_u32(&of, 15).ok().flatten().unwrap_or(0),
        decode_key,
        duration_secs,
        fav_count: opt_u32(&of, 38).ok().flatten().unwrap_or(0),
        fav_by_me: opt_u32(&of, 39).ok().flatten().unwrap_or(0) != 0,
        liked_by_me: opt_u32(&of, 6).ok().flatten().unwrap_or(0) != 0,
        avatar_url: p::optional_data(&of, 10)
            .ok()
            .flatten()
            .and_then(|b| p::decode(b).ok())
            .and_then(|cf| opt_str(&cf, 3).ok().flatten())
            .filter(|s| !s.is_empty()),
    })
}

fn strip_em_tags(s: &str) -> String {
    clean_search_html(s)
}

fn decode_finder_contact_profile(
    cf: &[p::Field],
    fans_override: Option<u32>,
    feed_override: Option<u32>,
) -> Result<Option<FinderCreatorProfile>> {
    let uname = opt_str(cf, 1)?
        .filter(|s| !s.trim().is_empty())
        .or_else(|| opt_str(cf, 25).ok().flatten().filter(|s| !s.trim().is_empty()))
        .unwrap_or_default();
    let nick = opt_str(cf, 2)?.unwrap_or_default();
    if uname.is_empty() && nick.is_empty() {
        return Ok(None);
    }
    Ok(Some(FinderCreatorProfile {
        username: uname,
        nickname: nick,
        avatar_url: opt_str(cf, 3)?.filter(|s| !s.is_empty()),
        signature: opt_str(cf, 5)?.unwrap_or_default(),
        followed: opt_u32(cf, 6)?.unwrap_or(0) != 0,
        fans_count: fans_override.or(opt_u32(cf, 24)?).unwrap_or(0),
        feed_count: feed_override.or(opt_u32(cf, 27)?).unwrap_or(0),
    }))
}

/// Encode `FinderUserPagePreviewRequest` (CGI 6611) matching WeChat 8.0.81:
/// `1=baseRequest, 2=finderBasereq(scene=79), 3=wxUsername, 4=contactType, 5=finderUsername, 6=scene`.
fn encode_finder_contact_preview_req(
    state: &AccountState,
    ios: bool,
    wx_username: &str,
    finder_username: &str,
    scene: u32,
) -> Result<Vec<u8>> {
    let preview_base = encode_finder_base_req(79)?;
    let mut fields = vec![
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, &preview_base),
    ];
    if !wx_username.is_empty() {
        fields.push(p::bytes(3, wx_username.as_bytes()));
    }
    if !finder_username.is_empty() {
        fields.push(p::uint(4, 3));
        fields.push(p::bytes(5, finder_username.as_bytes()));
        fields.push(p::uint(6, if scene == 1 { 6 } else { u64::from(scene) }));
    } else {
        fields.push(p::uint(6, u64::from(scene)));
    }
    p::message(&fields)
}

fn decode_finder_contact_preview_resp(f: &[p::Field]) -> Result<FinderReply> {
    let hide_feeds = opt_u32(f, 3)?.unwrap_or(0) == 1;
    let creator = match p::optional_data(f, 2)? {
        Some(cb) => match p::decode(cb) {
            Ok(cf) => decode_finder_contact_profile(&cf, None, None)?,
            Err(_) => None,
        },
        None => None,
    };
    let mut feeds = Vec::new();
    if !hide_feeds {
        for ob in repeated_bytes(f, 4) {
            if let Some(feed) = decode_finder_object(ob) {
                feeds.push(feed);
            }
        }
    }
    Ok(FinderReply {
        feeds,
        comments: Vec::new(),
        favorited: None,
        creator,
        has_more: false,
        last_buffer_base64: None,
        offset: 0,
    })
}

pub async fn finder_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    op: &str,
    query: Option<&str>,
    username: Option<&str>,
    object_id: Option<u64>,
    nonce_id: Option<&str>,
    last_buffer_base64: Option<&str>,
    offset: u32,
    before_submit: F,
) -> Result<FinderReply> {
    let op_s = op.to_owned();
    let op_dec = op_s.clone();
    let q = query.unwrap_or("").trim().to_owned();
    let user = username.unwrap_or("").trim().to_owned();
    let nonce = nonce_id.unwrap_or("").trim().to_owned();
    let oid = object_id.unwrap_or(0);
    let last_buf_bytes = last_buffer_base64
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| STANDARD.decode(s).ok())
        .filter(|b| !b.is_empty());
    let (cgi, path) = match op_s.as_str() {
        "user_page" => (FINDER_USER_PAGE_CGI, FINDER_USER_PAGE_PATH),
        "contact_preview" => (FINDER_USER_PAGE_PREVIEW_CGI, FINDER_USER_PAGE_PREVIEW_PATH),
        "comments" | "detail" => (FINDER_COMMENTS_CGI, FINDER_COMMENTS_PATH),
        "fav" | "unfav" => (FINDER_FAV_CGI, FINDER_FAV_PATH),
        _ => (FINDER_SEARCH_CGI, FINDER_SEARCH_PATH),
    };
    let direct_res = call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            if op_s == "contact_preview" {
                ensure!(!user.is_empty() || !q.is_empty(), "missing_wx_or_finder_username");
                let msg = encode_finder_contact_preview_req(state, ios, &user, &q, 1)?;
                return Ok((cgi, Cow::Borrowed(path), msg));
            }
            let mut fields = vec![p::bytes(1, &base_req_for(state, ios)?)];
            let fbase = encode_finder_base_req(0)?;
            match op_s.as_str() {
                "user_page" => {
                    ensure!(!user.is_empty(), "missing_finder_username");
                    fields.push(p::bytes(2, user.as_bytes()));
                    fields.push(p::uint(3, oid));
                    fields.push(p::uint(6, 1));
                    fields.push(p::bytes(7, &fbase));
                    if let Some(ref lb) = last_buf_bytes {
                        fields.push(p::bytes(8, lb));
                    }
                }
                "comments" | "detail" => {
                    ensure!(oid != 0, "missing_object_id");
                    fields.push(p::uint(2, oid));
                    fields.push(p::uint(4, 1));
                    if let Some(ref lb) = last_buf_bytes {
                        fields.push(p::bytes(5, lb));
                        fields.push(p::uint(10, 2));
                    }
                    if !user.is_empty() {
                        fields.push(p::bytes(7, user.as_bytes()));
                    }
                    fields.push(p::uint(9, 146));
                    if !nonce.is_empty() {
                        fields.push(p::bytes(12, nonce.as_bytes()));
                    }
                    fields.push(p::bytes(13, &fbase));
                }
                "fav" | "unfav" => {
                    // FinderFavReq: 2=finderBasereq, 3=objectId, 4=optype (1=fav, 2=unfav), 5=objectNonceId
                    ensure!(oid != 0, "missing_object_id");
                    fields.push(p::bytes(2, &fbase));
                    fields.push(p::uint(3, oid));
                    fields.push(p::uint(4, if op_s == "unfav" { 2 } else { 1 }));
                    if !nonce.is_empty() {
                        fields.push(p::bytes(5, nonce.as_bytes()));
                    }
                }
                _ => {
                    ensure!(!q.is_empty(), "missing_search_query");
                    fields.push(p::bytes(2, q.as_bytes()));
                    fields.push(p::uint(3, u64::from(offset)));
                    if let Some(ref lb) = last_buf_bytes {
                        fields.push(p::bytes(4, lb));
                    }
                    fields.push(p::uint(5, 0));
                    fields.push(p::bytes(7, &fbase));
                }
            }
            Ok((cgi, Cow::Borrowed(path), p::message(&fields)?))
        },
        move |_, raw| {
            ensure!(raw.len() <= MAX_MESSAGE_BYTES, "finder_response_too_large");
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)?;
            let mut feeds = Vec::new();
            let mut comments = Vec::new();
            let mut creator: Option<FinderCreatorProfile> = None;
            let mut has_more = false;
            let mut last_buffer_base64: Option<String> = None;
            let mut resp_offset = 0u32;
            if op_dec == "contact_preview" {
                return decode_finder_contact_preview_resp(&f);
            } else if op_dec == "detail" {
                if let Some(ob) = p::optional_data(&f, 3)? {
                    if let Some(feed) = decode_finder_object(ob) {
                        feeds.push(feed);
                    }
                }
            } else if op_dec == "comments" {
                if let Some(ob) = p::optional_data(&f, 3)? {
                    if let Some(feed) = decode_finder_object(ob) {
                        feeds.push(feed);
                    }
                }
                // FinderCommentInfo: 1=username, 2=nickname, 3=content, 4=commentId, 9=createtime, 13=likeCount
                for cb in repeated_bytes(&f, 2) {
                    if let Ok(cf) = p::decode(cb) {
                        let cid = opt_u64(&cf, 4)?.unwrap_or(0).to_string();
                        let content = opt_str(&cf, 3)?.unwrap_or_default();
                        if !content.is_empty() {
                            comments.push(FinderCommentEntry {
                                comment_id: cid,
                                nickname: opt_str(&cf, 2)?.unwrap_or_else(|| "用户".into()),
                                content,
                                create_time: opt_u32(&cf, 9)?.unwrap_or(0),
                                like_count: opt_u32(&cf, 13)?.unwrap_or(0),
                            });
                        }
                    }
                }
                last_buffer_base64 = opt_bytes(&f, 4)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b));
                has_more = opt_u32(&f, 7)?.unwrap_or(0) != 0 && last_buffer_base64.is_some();
            } else if op_dec == "user_page" {
                for ob in repeated_bytes(&f, 2) {
                    if let Some(feed) = decode_finder_object(ob) {
                        feeds.push(feed);
                    }
                }
                // FinderUserPageResponse: 5=contact, 6=feedsCount, 7=continueFlag, 9=fansCount, 10=lastBuffer
                if let Ok(Some(cb)) = p::optional_data(&f, 5) {
                    if let Ok(cf) = p::decode(cb) {
                        creator = decode_finder_contact_profile(&cf, opt_u32(&f, 9)?, opt_u32(&f, 6)?)?;
                    }
                }
                has_more = opt_u32(&f, 7)?.unwrap_or(0) != 0;
                last_buffer_base64 = opt_bytes(&f, 10)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b));
            } else if op_dec != "fav" && op_dec != "unfav" {
                // FinderSearchResponse: 2=infoList (FinderSearchInfo), 3=offset, 4=continueFlag, 5=objectList (FinderObject), 6=lastBuff, 9=objectContinueFlag
                for ob in repeated_bytes(&f, 5) {
                    if let Some(feed) = decode_finder_object(ob) {
                        feeds.push(feed);
                    }
                }
                for ib in repeated_bytes(&f, 2) {
                    if let Ok(inf) = p::decode(ib) {
                        let contact = p::optional_data(&inf, 1)?
                            .and_then(|cb| p::decode(cb).ok());
                        let uname = contact
                            .as_ref()
                            .and_then(|c| opt_str(c, 1).ok().flatten())
                            .unwrap_or_default();
                        let nick = opt_str(&inf, 2)?
                            .or_else(|| contact.as_ref().and_then(|c| opt_str(c, 2).ok().flatten()))
                            .map(|s| strip_em_tags(&s))
                            .unwrap_or_default();
                        let desc = opt_str(&inf, 3)?
                            .or_else(|| contact.as_ref().and_then(|c| opt_str(c, 5).ok().flatten()))
                            .map(|s| strip_em_tags(&s))
                            .unwrap_or_default();
                        let cover = contact.as_ref().and_then(|c| opt_str(c, 3).ok().flatten());
                        if !uname.is_empty() || !nick.is_empty() {
                            feeds.push(FinderFeedSummary {
                                object_id: String::new(),
                                nonce_id: String::new(),
                                username: uname,
                                nickname: nick,
                                description: desc,
                                cover_url: cover,
                                media_url: None,
                                like_count: opt_u32(&inf, 4)?.unwrap_or(0),
                                comment_count: 0,
                                decode_key: None,
                                duration_secs: 0,
                                fav_count: 0,
                                fav_by_me: false,
                                liked_by_me: false,
                                avatar_url: None,
                            });
                        }
                    }
                }
                let (next_off, more, buf) = decode_finder_search_pagination(&f, offset)?;
                resp_offset = next_off;
                has_more = more;
                last_buffer_base64 = buf;
            }
            Ok(FinderReply {
                feeds,
                comments,
                favorited: match op_dec.as_str() {
                    "fav" => Some(true),
                    "unfav" => Some(false),
                    _ => None,
                },
                creator,
                has_more,
                last_buffer_base64,
                offset: resp_offset,
            })
        },
        &before_submit,
    )
    .await;

    // Fallback for friend contact_preview when scene=1 returns no creator: retry once with scene=6.
    if op == "contact_preview" && q.is_empty() && !user.is_empty() {
        if let Ok(ref reply) = direct_res {
            if reply.creator.is_none() {
                let user_fb = user.clone();
                if let Ok(fb_reply) = call_cgi_with_ios_fallback(
                    rpc,
                    move |state, ios| {
                        let msg = encode_finder_contact_preview_req(state, ios, &user_fb, "", 6)?;
                        Ok((FINDER_USER_PAGE_PREVIEW_CGI, Cow::Borrowed(FINDER_USER_PAGE_PREVIEW_PATH), msg))
                    },
                    |_, raw| {
                        ensure!(raw.len() <= MAX_MESSAGE_BYTES, "finder_response_too_large");
                        let f = p::decode(raw)?;
                        check_base_response(ExtensionService::Ecosystem, &f)?;
                        decode_finder_contact_preview_resp(&f)
                    },
                    &before_submit,
                )
                .await
                {
                    if fb_reply.creator.is_some() {
                        return Ok(fb_reply);
                    }
                }
            }
        }
    }

    // Desktop fallback for comments via H5Auth + H5ExtTransfer (`pc_findergetcommentdetail`)
    if op == "comments" {
        if let Err(ref err) = direct_res {
            if !wechat_ext_rpc::is_session_rejected_any(err) && oid != 0 {
                let req_json = serde_json::json!({
                    "direction": 2,
                    "need_object": 0,
                    "objectid": oid.to_string(),
                    "object_nonce_id": nonce,
                    "scene": 146,
                })
                .to_string();
                if let Ok(json_str) = h5_ext_transfer_guarded(
                    rpc,
                    "finderLive",
                    "https://channels.weixin.qq.com/",
                    FINDER_PC_COMMENTS_CMD as u32,
                    FINDER_PC_COMMENTS_ROUTE,
                    &req_json,
                    &before_submit,
                )
                .await
                {
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&json_str) {
                        let mut comments = Vec::new();
                        if let Some(arr) = v.get("comment_info").and_then(|x| x.as_array()) {
                            for c in arr {
                                let content = c.get("content").and_then(|x| x.as_str()).unwrap_or("").to_owned();
                                if !content.is_empty() {
                                    comments.push(FinderCommentEntry {
                                        comment_id: c.get("comment_id").and_then(|x| x.as_str()).unwrap_or("").to_owned(),
                                        nickname: c.get("nickname").and_then(|x| x.as_str()).unwrap_or("用户").to_owned(),
                                        content,
                                        create_time: c.get("createtime").and_then(|x| x.as_u64()).unwrap_or(0) as u32,
                                        like_count: c.get("like_count").and_then(|x| x.as_u64()).unwrap_or(0) as u32,
                                    });
                                }
                            }
                        }
                        return Ok(FinderReply {
                            feeds: vec![],
                            comments,
                            favorited: None,
                            creator: None,
                            has_more: false,
                            last_buffer_base64: None,
                            offset: 0,
                        });
                    }
                }
            }
        }
    }
    direct_res
}

// ============================================================================
// 6. WeRun & CardPack (Read-Only)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunRankEntry {
    pub username: String,
    pub nickname: String,
    pub steps: u32,
    pub rank: u32,
    pub like_count: u32,
    pub liked_by_me: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunRankReply {
    pub rank_id: Option<String>,
    pub champion_cover_url: Option<String>,
    pub champion_motto: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub donation_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_cover_url: Option<String>,
    pub entries: Vec<WeRunRankEntry>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunActionButton {
    pub title: String,
    pub url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon_url: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunStepDay {
    pub timestamp: u32,
    pub steps: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunLikeUser {
    pub username: String,
    pub timestamp: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WeRunUserProfile {
    pub username: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub motto: Option<String>,
    pub today_steps: u32,
    pub rank: u32,
    pub like_count: u32,
    pub is_liked: bool,
    pub is_liked_cover: bool,
    pub is_follower: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub donation_url: Option<String>,
    pub buttons: Vec<WeRunActionButton>,
    pub follows: Vec<String>,
    pub recent_steps: Vec<WeRunStepDay>,
    #[serde(default)]
    pub like_list: Vec<WeRunLikeUser>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CardPackEntry {
    pub card_id: String,
    pub title: String,
    pub subtitle: String,
    pub brand_name: String,
    pub card_type: String,
}

pub fn encode_werun_rank_like_req(
    state: &AccountState,
    rank_id: Option<&str>,
    ios: bool,
) -> Result<Vec<u8>> {
    // GetUserRankLikeCountRequest: 1=baseRequest, 2=latestrank, 3=rankid,
    // 4=appusername ("gh_43f2581f6fd6"), 5=championname (""), 6=showClockin (false)
    let rid = rank_id.map(str::trim).filter(|s| !s.is_empty());
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        boolean(2, rid.is_none()),
        p::bytes(3, rid.unwrap_or("").as_bytes()),
        p::bytes(4, WERUN_APP_USERNAME.as_bytes()),
        p::bytes(5, b""),
        boolean(6, false),
    ])
}

fn decode_like_item(bytes: &[u8]) -> Option<WeRunRankEntry> {
    // likeItem: 1=username, 2=score (steps), 3=ranknum, 4=likecount, 5=likestate
    let lf = p::decode(bytes).ok()?;
    let username = opt_str(&lf, 1).ok().flatten()?;
    if username.is_empty() {
        return None;
    }
    let steps = opt_u32(&lf, 2).ok().flatten().unwrap_or(0);
    let rank = opt_u32(&lf, 3).ok().flatten().unwrap_or(0);
    let like_count = opt_u32(&lf, 4).ok().flatten().unwrap_or(0);
    let liked_by_me = opt_u32(&lf, 5).ok().flatten().unwrap_or(0) != 0;
    Some(WeRunRankEntry {
        nickname: username.clone(),
        username,
        steps,
        rank,
        like_count,
        liked_by_me,
    })
}

pub fn decode_werun_rank_like_resp(raw: &[u8]) -> Result<WeRunRankReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "werun_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let champion_cover_url = opt_str(&f, 5)?.filter(|s| !s.trim().is_empty()).or(opt_str(&f, 17)?.filter(|s| !s.trim().is_empty()));
    let champion_motto = opt_str(&f, 6)?.filter(|s| !s.trim().is_empty());
    let rank_id = opt_str(&f, 7)?.filter(|s| !s.trim().is_empty());
    let donation_url = opt_str(&f, 14)?.filter(|s| !s.trim().is_empty());
    let my_cover_url = opt_str(&f, 17)?.filter(|s| !s.trim().is_empty());
    let mut entries = Vec::new();
    for rb in repeated_bytes(&f, 2) {
        if let Some(item) = decode_like_item(rb) {
            entries.push(item);
        }
    }
    if let Some(my_bytes) = p::optional_data(&f, 18)? {
        if let Some(me) = decode_like_item(my_bytes) {
            if !entries.iter().any(|e| e.username == me.username) {
                entries.push(me);
            }
        }
    }
    entries.sort_by(|a, b| {
        (a.rank == 0, a.rank, std::cmp::Reverse(a.steps))
            .cmp(&(b.rank == 0, b.rank, std::cmp::Reverse(b.steps)))
    });
    for (idx, entry) in entries.iter_mut().enumerate() {
        if entry.rank == 0 {
            entry.rank = (idx + 1) as u32;
        }
    }
    Ok(WeRunRankReply {
        rank_id,
        champion_cover_url,
        champion_motto,
        donation_url,
        my_cover_url,
        entries,
    })
}

pub fn decode_werun_rank_resp(raw: &[u8], own_username: &str) -> Result<Vec<WeRunRankEntry>> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "werun_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let my_rank = opt_u32(&f, 19)?.unwrap_or(1).max(1);
    let my_likes = opt_u32(&f, 22)?.unwrap_or(0);
    let mut entries = Vec::new();

    // Check tag=4 rankdesc (1=title, 2=score) and tag=14 steps (StepItem: 1=timestamp, 2=step)
    let desc_score = p::optional_data(&f, 4)?
        .and_then(|b| p::decode(b).ok())
        .and_then(|df| opt_u32(&df, 2).ok().flatten());
    let latest_step = repeated_bytes(&f, 14)
        .into_iter()
        .filter_map(|sb| p::decode(sb).ok().and_then(|sf| opt_u32(&sf, 2).ok().flatten()))
        .last();
    if let Some(steps) = desc_score.or(latest_step) {
        if !own_username.is_empty() {
            entries.push(WeRunRankEntry {
                username: own_username.to_owned(),
                nickname: own_username.to_owned(),
                steps,
                rank: my_rank,
                like_count: my_likes,
                liked_by_me: false,
            });
        }
    }

    if entries.is_empty() {
        // Check tag=5 ranklist / tag=6 rankdetaillist (rankDetail: 1=title, 2=score)
        for (idx, rb) in repeated_bytes(&f, 5)
            .into_iter()
            .chain(repeated_bytes(&f, 6).into_iter())
            .enumerate()
        {
            if let Ok(rf) = p::decode(rb) {
                let title = opt_str(&rf, 1)?.unwrap_or_default();
                let score = opt_u32(&rf, 2)?.unwrap_or(0);
                if !title.is_empty() {
                    entries.push(WeRunRankEntry {
                        username: format!("rank_{}", idx + 1),
                        nickname: title,
                        steps: score,
                        rank: (idx + 1) as u32,
                        like_count: if idx == 0 { my_likes } else { 0 },
                        liked_by_me: false,
                    });
                }
            }
        }
    }
    if entries.is_empty() {
        // Fallback to tag=21 sportrecord (SportRecord: 2=appName, 4=sportName, 5=sportNum)
        for (idx, sb) in repeated_bytes(&f, 21).into_iter().enumerate() {
            if let Ok(sf) = p::decode(sb) {
                let app_name = opt_str(&sf, 2)?.unwrap_or_else(|| "微信运动".into());
                let sport_name = opt_str(&sf, 4)?.unwrap_or_else(|| app_name.clone());
                let steps = opt_u32(&sf, 5)?.unwrap_or(0);
                entries.push(WeRunRankEntry {
                    username: format!("sport_{}", idx + 1),
                    nickname: sport_name,
                    steps,
                    rank: (idx + 1) as u32,
                    like_count: 0,
                    liked_by_me: false,
                });
            }
        }
    }
    Ok(entries)
}

pub fn encode_werun_user_profile_req(
    state: &AccountState,
    username: &str,
    ios: bool,
) -> Result<Vec<u8>> {
    let target = if username.trim().is_empty() {
        state.own_username.trim()
    } else {
        username.trim()
    };
    ensure!(!target.is_empty(), "invalid_werun_username");
    // GetUserRankDetailRequest: 1=baseRequest, 2=username, 3=appusername, 4=showClockin
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, target.as_bytes()),
        p::bytes(3, WERUN_APP_USERNAME.as_bytes()),
        boolean(4, true),
    ])
}

pub fn decode_werun_user_profile_resp(raw: &[u8], username: &str) -> Result<WeRunUserProfile> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "werun_response_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;

    let cover_url = opt_str(&f, 2)?.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
    let motto = opt_str(&f, 3)?.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
    let desc_score = p::optional_data(&f, 4)?
        .and_then(|b| p::decode(b).ok())
        .and_then(|df| opt_u32(&df, 2).ok().flatten());

    let mut recent_steps = Vec::new();
    for sb in repeated_bytes(&f, 14) {
        if let Ok(sf) = p::decode(sb) {
            let timestamp = opt_u32(&sf, 1)?.unwrap_or(0);
            let steps = opt_u32(&sf, 2)?.unwrap_or(0);
            if timestamp > 0 || steps > 0 {
                recent_steps.push(WeRunStepDay { timestamp, steps });
            }
        }
    }

    let mut follows = Vec::new();
    for fb in repeated_bytes(&f, 15) {
        if let Ok(ff) = p::decode(fb) {
            if let Some(u) = opt_str(&ff, 2)?.or(opt_str(&ff, 1)?).filter(|s| !s.trim().is_empty()) {
                follows.push(u.trim().to_owned());
            }
        } else if let Ok(raw_s) = std::str::from_utf8(fb) {
            let trimmed = raw_s.trim();
            if !trimmed.is_empty() {
                follows.push(trimmed.to_owned());
            }
        }
    }

    let is_follower = opt_u32(&f, 16)?.unwrap_or(0) != 0;
    let mut buttons = Vec::new();
    let mut donation_url = None;
    for bb in repeated_bytes(&f, 17) {
        if let Ok(bf) = p::decode(bb) {
            let url = opt_str(&bf, 1)?.unwrap_or_default().trim().to_owned();
            let title = opt_str(&bf, 2)?.unwrap_or_default().trim().to_owned();
            let icon_url = opt_str(&bf, 3)?.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty());
            if donation_url.is_none()
                && !url.is_empty()
                && (title.contains("捐赠") || url.contains("donate") || url.contains("gongyi"))
            {
                donation_url = Some(url.clone());
            }
            if !title.is_empty() || !url.is_empty() {
                buttons.push(WeRunActionButton { title, url, icon_url });
            }
        }
    }

    let is_liked_cover = opt_u32(&f, 18)?.unwrap_or(0) != 0;
    let rank = opt_u32(&f, 19)?.unwrap_or(0);

    let mut sport_steps: Option<u32> = None;
    for sb in repeated_bytes(&f, 21) {
        if let Ok(sf) = p::decode(sb) {
            let sport_name = opt_str(&sf, 4)?.unwrap_or_default();
            let sport_unit = opt_str(&sf, 6)?.unwrap_or_default();
            let is_step = sport_name == "步数"
                || sport_name.contains("步数")
                || sport_name.eq_ignore_ascii_case("steps")
                || sport_unit == "步";
            if let Some(num) = opt_u32(&sf, 5)? {
                if is_step || sport_steps.is_none() || (sport_steps == Some(0) && num > 0) {
                    sport_steps = Some(num);
                    if is_step {
                        break;
                    }
                }
            }
        }
    }

    let latest_step = recent_steps
        .iter()
        .max_by_key(|d| d.timestamp)
        .map(|d| d.steps);
    let today_steps = desc_score.or(sport_steps).or(latest_step).unwrap_or(0);
    let like_count = opt_u32(&f, 22)?.unwrap_or(0);
    let mut like_list = Vec::new();
    for lb in repeated_bytes(&f, 23) {
        if let Ok(lf) = p::decode(lb) {
            if let Some(u) = opt_str(&lf, 2)?.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()) {
                like_list.push(WeRunLikeUser {
                    username: u,
                    timestamp: opt_u32(&lf, 1)?.unwrap_or(0),
                });
            }
        }
    }
    let is_liked = opt_u32(&f, 24)?.unwrap_or(0) != 0;

    Ok(WeRunUserProfile {
        username: username.trim().to_owned(),
        cover_url,
        motto,
        today_steps,
        rank,
        like_count,
        is_liked,
        is_liked_cover,
        is_follower,
        donation_url,
        buttons,
        follows,
        recent_steps,
        like_list,
    })
}

pub async fn fetch_werun_user_profile_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    username: &str,
    before_submit: F,
) -> Result<WeRunUserProfile> {
    let target = username.trim().to_owned();
    call_cgi_ios_first(
        rpc,
        move |state, ios| {
            Ok((
                WERUN_RANK_CGI,
                Cow::Borrowed(WERUN_RANK_PATH),
                encode_werun_user_profile_req(state, &target, ios)?,
            ))
        },
        move |state, raw| {
            let effective_name = if username.trim().is_empty() {
                state.own_username.as_str()
            } else {
                username.trim()
            };
            decode_werun_user_profile_resp(raw, effective_name)
        },
        before_submit,
    )
    .await
}

pub async fn fetch_werun_rank_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    rank_id: Option<&str>,
    before_submit: F,
) -> Result<WeRunRankReply> {
    let rid = rank_id.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
    let rid_req = rid.clone();
    let mut like_res = call_cgi_with_ios_fallback(
        rpc,
        move |state, ios| {
            Ok((
                WERUN_RANK_LIKE_CGI,
                Cow::Borrowed(WERUN_RANK_LIKE_PATH),
                encode_werun_rank_like_req(state, rid_req.as_deref(), ios)?,
            ))
        },
        |_, raw| decode_werun_rank_like_resp(raw),
        &before_submit,
    )
    .await;

    if let Ok(ref mut reply) = like_res {
        if !reply.entries.is_empty() {
            if reply.champion_cover_url.is_none() {
                if let Some(first) = reply.entries.first() {
                    if let Ok(prof) =
                        fetch_werun_user_profile_guarded(rpc, &first.username, || Ok(())).await
                    {
                        if let Some(cover) = prof.cover_url.filter(|s| !s.trim().is_empty()) {
                            reply.champion_cover_url = Some(cover);
                        }
                        if reply.champion_motto.is_none() {
                            reply.champion_motto = prof.motto;
                        }
                    }
                }
            }
            return like_res;
        }
    } else if let Err(ref err) = like_res {
        if wechat_ext_rpc::is_session_rejected_any(err) {
            return like_res;
        }
    }

    if rid.is_some() {
        return like_res;
    }

    let detail_res = call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::bytes(2, state.own_username.as_bytes()),
                p::bytes(3, WERUN_APP_USERNAME.as_bytes()),
            ])?;
            Ok((WERUN_RANK_CGI, Cow::Borrowed(WERUN_RANK_PATH), req))
        },
        |state, raw| decode_werun_rank_resp(raw, &state.own_username),
        &before_submit,
    )
    .await;

    match detail_res {
        Ok(entries) if !entries.is_empty() => Ok(WeRunRankReply {
            rank_id: None,
            champion_cover_url: None,
            champion_motto: None,
            donation_url: None,
            my_cover_url: None,
            entries,
        }),
        _ => like_res,
    }
}

pub fn encode_werun_like_req_with_base(
    state: &AccountState,
    username: &str,
    rank_id: &str,
    like: bool,
    ios: bool,
) -> Result<Vec<u8>> {
    ensure!(!username.trim().is_empty(), "invalid_werun_username");
    let u = username.trim().as_bytes();
    p::message(&[
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, u),
        p::bytes(3, WERUN_APP_USERNAME.as_bytes()),
        p::uint(4, if like { 1 } else { 0 }),
        p::bytes(5, rank_id.trim().as_bytes()),
        p::bytes(6, u),
    ])
}

pub async fn like_werun_friend_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    username: &str,
    rank_id: Option<&str>,
    like: bool,
    before_submit: F,
) -> Result<()> {
    let target = username.trim().to_owned();
    let rid = rank_id.unwrap_or("").trim().to_owned();
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            Ok((
                WERUN_ADD_LIKE_CGI,
                Cow::Borrowed(WERUN_ADD_LIKE_PATH),
                encode_werun_like_req_with_base(state, &target, &rid, like, ios)?,
            ))
        },
        |_, raw| {
            let f = p::decode(raw)?;
            check_base_response(ExtensionService::Ecosystem, &f)
        },
        before_submit,
    )
    .await
}

fn decode_card_primary_element(bytes: &[u8]) -> Option<CardPackEntry> {
    // CardPrimaryPkgElement: 1=cardHomePageId, 2=primaryElementWording, 4=primaryElementSkipWording
    let ef = p::decode(bytes).ok()?;
    let title = opt_str(&ef, 2).ok().flatten()?;
    if title.is_empty() {
        return None;
    }
    let id = opt_u32(&ef, 1).ok().flatten().unwrap_or(0);
    let subtitle = opt_str(&ef, 4).ok().flatten().unwrap_or_default();
    Some(CardPackEntry {
        card_id: format!("home_{id}"),
        title,
        subtitle,
        brand_name: "微信卡包".into(),
        card_type: "卡券分类".into(),
    })
}

fn extract_card_entries_from_json(val: &serde_json::Value, out: &mut Vec<CardPackEntry>) {
    match val {
        serde_json::Value::Array(arr) => {
            for item in arr.iter().take(60) {
                extract_card_entries_from_json(item, out);
            }
        }
        serde_json::Value::Object(obj) => {
            let card_id = obj
                .get("card_id")
                .or_else(|| obj.get("card_tp_id"))
                .or_else(|| obj.get("cardId"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            let title = obj
                .get("title")
                .or_else(|| obj.get("card_name"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if (!card_id.is_empty() || !title.is_empty()) && out.len() < 60 {
                let subtitle = obj
                    .get("sub_title")
                    .or_else(|| obj.get("subtitle"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_owned();
                let brand_name = obj
                    .get("brand_name")
                    .or_else(|| obj.get("brandName"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_owned();
                let card_type = obj
                    .get("card_type_name")
                    .or_else(|| obj.get("card_type"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("优惠券")
                    .trim()
                    .to_owned();
                out.push(CardPackEntry {
                    card_id: card_id.to_owned(),
                    title: if title.is_empty() { card_id.to_owned() } else { title.to_owned() },
                    subtitle,
                    brand_name,
                    card_type,
                });
            }
            for key in [
                "card_list",
                "expiring_list",
                "member_card_list",
                "nearby_list",
                "general_list",
                "list",
                "items",
            ] {
                if let Some(child) = obj.get(key) {
                    extract_card_entries_from_json(child, out);
                }
            }
        }
        _ => {}
    }
}

pub fn decode_card_pack_resp(raw: &[u8]) -> Result<Vec<CardPackEntry>> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "card_pack_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut out = Vec::new();
    if let Some(json_str) = opt_str(&f, 2)? {
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(&json_str) {
            extract_card_entries_from_json(&val, &mut out);
        }
    }
    // GetCardsLayoutResponse: tag=4 cardsHomePageList (tag=1 repeated CardPrimaryPkgElement)
    if let Some(home_bytes) = p::optional_data(&f, 4)? {
        if let Ok(hf) = p::decode(home_bytes) {
            for eb in repeated_bytes(&hf, 1) {
                if let Some(entry) = decode_card_primary_element(eb) {
                    if !out.iter().any(|c| c.title == entry.title) {
                        out.push(entry);
                    }
                }
            }
        }
    }
    // tag=6 secEntranceCardList (tag=1 repeated SecEntranceCard -> tag=2 repeated CardPrimaryPkgElement)
    if let Some(sec_bytes) = p::optional_data(&f, 6)? {
        if let Ok(sf) = p::decode(sec_bytes) {
            for sc in repeated_bytes(&sf, 1) {
                if let Ok(scf) = p::decode(sc) {
                    for eb in repeated_bytes(&scf, 2) {
                        if let Some(entry) = decode_card_primary_element(eb) {
                            if !out.iter().any(|c| c.title == entry.title) {
                                out.push(entry);
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(out)
}

pub async fn fetch_card_pack_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    before_submit: F,
) -> Result<Vec<CardPackEntry>> {
    let layout_res = call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            // GetCardsLayoutRequest: 1=baseRequest, 2=latitude, 3=longitude, 4=scene, 5=layoutBuff
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                double(2, 0.0),
                double(3, 0.0),
                p::uint(4, 1),
                p::bytes(5, b""),
            ])?;
            Ok((CARD_PACK_LIST_CGI, Cow::Borrowed(CARD_PACK_LIST_PATH), req))
        },
        |_, raw| decode_card_pack_resp(raw),
        &before_submit,
    )
    .await;

    if let Ok(ref list) = layout_res {
        if !list.is_empty() {
            return layout_res;
        }
    }
    if let Err(ref err) = layout_res {
        if wechat_ext_rpc::is_session_rejected_any(err) {
            return layout_res;
        }
    }

    let home_res = call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            // GetCardsHomePageLayoutRequest: 1=baseRequest, 2=latitude, 3=longitude, 4=buff, 5=redBuff
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                double(2, 0.0),
                double(3, 0.0),
                p::bytes(4, b""),
                p::bytes(5, b""),
            ])?;
            Ok((CARD_HOMEPAGE_CGI, Cow::Borrowed(CARD_HOMEPAGE_PATH), req))
        },
        |_, raw| decode_card_pack_resp(raw),
        &before_submit,
    )
    .await;

    match home_res {
        Ok(list) if !list.is_empty() => Ok(list),
        _ => layout_res.or(home_res),
    }
}

// ============================================================================
// 7. Chat Migration QR Inspector
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MigrationQrSummary {
    pub raw_uri: String,
    pub protocol_kind: String,
    pub host_hint: Option<String>,
    pub port_hint: Option<u16>,
    pub session_id: Option<String>,
    pub is_valid_migration_qr: bool,
}

pub fn inspect_migration_qr(raw_uri: &str) -> MigrationQrSummary {
    let trimmed = raw_uri.trim();
    let parsed = url::Url::parse(trimmed).ok();
    let is_migration = trimmed.starts_with("weixin://dl/chatmigrate")
        || trimmed.starts_with("wxchatmigrate://")
        || trimmed.contains("chatmigration");
    let host_hint = parsed.as_ref().and_then(|u| {
        u.query_pairs()
            .find(|(k, _)| matches!(k.as_ref(), "ip" | "host"))
            .map(|(_, v)| v.into_owned())
    });
    let port_hint = parsed.as_ref().and_then(|u| {
        u.query_pairs()
            .find(|(k, _)| k == "port")
            .and_then(|(_, v)| v.parse::<u16>().ok())
    });
    let session_id = parsed.as_ref().and_then(|u| {
        u.query_pairs()
            .find(|(k, _)| matches!(k.as_ref(), "id" | "session" | "ticket"))
            .map(|(_, v)| v.into_owned())
    });
    MigrationQrSummary {
        raw_uri: trimmed.to_owned(),
        protocol_kind: if is_migration { "WeChat LAN Migration".into() } else { "Unknown".into() },
        host_hint,
        port_hint,
        session_id,
        is_valid_migration_qr: is_migration,
    }
}

pub const GET_CONNECT_INFO_CGI: u16 = 595;
pub const GET_CONNECT_INFO_PATH: &str = "/cgi-bin/micromsg-bin/getconnectinfo";

#[derive(Debug, Clone)]
pub struct ConnectInfoEndpoint {
    pub ip: String,
    pub ports: Vec<u16>,
}

pub struct ResolvedConnectInfo {
    pub id: String,
    pub key: zeroize::Zeroizing<Vec<u8>>,
    pub hello: String,
    pub ok: String,
    pub conn_type: u32,
    pub addrs: Vec<ConnectInfoEndpoint>,
    pub resource: String,
    pub pc_name: String,
    pub pc_acct_name: String,
    pub encry_flag: u32,
    pub scene: u32,
    pub data_size: u64,
    pub wifi_name: String,
    pub own_account: String,
}

fn decode_packed_u32s(mut bytes: &[u8]) -> Vec<u32> {
    let mut out = Vec::new();
    while !bytes.is_empty() {
        let mut val: u64 = 0;
        let mut shift = 0u32;
        let mut idx = 0usize;
        let mut done = false;
        while idx < bytes.len() && shift < 64 {
            let b = bytes[idx];
            idx += 1;
            val |= u64::from(b & 0x7f) << shift;
            if (b & 0x80) == 0 {
                done = true;
                break;
            }
            shift += 7;
        }
        if !done {
            break;
        }
        out.push(val as u32);
        bytes = &bytes[idx..];
    }
    out
}

fn decode_connect_info_addr(raw: &[u8]) -> Option<ConnectInfoEndpoint> {
    let f = p::decode(raw).ok()?;
    let ip = opt_str(&f, 1).ok().flatten()?;
    if ip.is_empty() {
        return None;
    }
    let mut ports = Vec::new();
    for field in &f {
        if field.number == 2 {
            match &field.value {
                p::Value::Varint(v) => {
                    if let Ok(port) = u16::try_from(*v) {
                        if port > 0 {
                            ports.push(port);
                        }
                    }
                }
                p::Value::Bytes(b) => {
                    for v in decode_packed_u32s(b) {
                        if let Ok(port) = u16::try_from(v) {
                            if port > 0 {
                                ports.push(port);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }
    if ports.is_empty() {
        return None;
    }
    Some(ConnectInfoEndpoint { ip, ports })
}

pub fn decode_get_connect_info_resp(raw: &[u8], own_account: &str) -> Result<ResolvedConnectInfo> {
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let id = opt_str(&f, 2)?.unwrap_or_default();
    let key_bytes = p::optional_data(&f, 3)?
        .and_then(|b| p::decode(b).ok())
        .and_then(|kf| p::optional_data(&kf, 2).ok().flatten().map(|s| s.to_vec()))
        .unwrap_or_default();
    ensure!(!id.is_empty() && !key_bytes.is_empty(), "无效的迁移连接凭证");
    let hello = opt_str(&f, 4)?.unwrap_or_default();
    let ok = opt_str(&f, 5)?.unwrap_or_default();
    let conn_type = opt_u32(&f, 6)?.unwrap_or(0);
    let addrs: Vec<ConnectInfoEndpoint> = repeated_bytes(&f, 8)
        .into_iter()
        .filter_map(decode_connect_info_addr)
        .collect();
    ensure!(!addrs.is_empty(), "未返回可用的局域网连接地址");
    let resource = opt_str(&f, 9)?.unwrap_or_default();
    let pc_name = opt_str(&f, 10)?.unwrap_or_default();
    let pc_acct_name = opt_str(&f, 11)?.unwrap_or_default();
    let encry_flag = opt_u32(&f, 12)?.unwrap_or(0);
    let scene = opt_u32(&f, 13)?.unwrap_or(0);
    let data_size = opt_u64(&f, 14)?.unwrap_or(0);
    let wifi_name = opt_str(&f, 15)?.unwrap_or_default();
    Ok(ResolvedConnectInfo {
        id,
        key: zeroize::Zeroizing::new(key_bytes),
        hello,
        ok,
        conn_type,
        addrs,
        resource,
        pc_name,
        pc_acct_name,
        encry_flag,
        scene,
        data_size,
        wifi_name,
        own_account: own_account.to_owned(),
    })
}

pub async fn resolve_migration_connect_info<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    raw_uri: &str,
    before_submit: F,
) -> Result<ResolvedConnectInfo> {
    let trimmed = raw_uri.trim().to_owned();
    ensure!(!trimmed.is_empty() && trimmed.len() <= 4096, "二维码内容为空或过长");
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            let req = p::message(&[
                p::bytes(1, &base_req_for(state, ios)?),
                p::bytes(2, trimmed.as_bytes()),
            ])?;
            Ok((GET_CONNECT_INFO_CGI, Cow::Borrowed(GET_CONNECT_INFO_PATH), req))
        },
        |state, raw| decode_get_connect_info_resp(raw, &state.own_username),
        before_submit,
    )
    .await
}

pub const BAK_CHAT_CREATE_QRCODE_CGI: u16 = 704;
pub const BAK_CHAT_CREATE_QRCODE_PATH: &str = "/cgi-bin/micromsg-bin/bakchatcreateqrcode";

pub struct CreatedMigrationServerTicket {
    pub id: String,
    pub key: zeroize::Zeroizing<Vec<u8>>,
    pub hello: String,
    pub ok: String,
    pub encry_flag: u32,
    pub qrcode_url: String,
    pub ticket: String,
    pub own_account: String,
}

pub fn decode_bak_chat_create_qrcode_resp(
    raw: &[u8],
    own_account: &str,
) -> Result<CreatedMigrationServerTicket> {
    let f = p::decode(raw)?;
    // Note: Field 1 in BakChatCreateQRCodeResponse is uint32 Ret directly, NOT BaseResponse.
    let ret = opt_u32(&f, 1)?.unwrap_or(1);
    ensure!(ret == 0, "bakchatcreateqrcode 失败 (ret={ret})");
    let qrcode_url = opt_str(&f, 3)?.unwrap_or_default();
    let key_bytes = p::optional_data(&f, 4)?
        .and_then(|b| p::decode(b).ok())
        .and_then(|kf| p::optional_data(&kf, 2).ok().flatten().map(|s| s.to_vec()))
        .unwrap_or_default();
    let hello = opt_str(&f, 5)?.unwrap_or_default();
    let ok = opt_str(&f, 6)?.unwrap_or_default();
    let encry_flag = opt_u32(&f, 7)?.unwrap_or(0);
    let id = opt_str(&f, 8)?.unwrap_or_default();
    let ticket = opt_str(&f, 9)?.unwrap_or_default();
    ensure!(
        !id.is_empty() && !key_bytes.is_empty() && !hello.is_empty() && !ok.is_empty(),
        "服务端未返回有效的迁移接收凭证"
    );
    Ok(CreatedMigrationServerTicket {
        id,
        key: zeroize::Zeroizing::new(key_bytes),
        hello,
        ok,
        encry_flag,
        qrcode_url,
        ticket,
        own_account: own_account.to_owned(),
    })
}

pub async fn create_migration_pc_server_session<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    addrs: &[ConnectInfoEndpoint],
    pc_name: &str,
    wifi_name: &str,
    scene: u32,
    before_submit: F,
) -> Result<CreatedMigrationServerTicket> {
    ensure!(!addrs.is_empty(), "缺少有效的局域网监听地址");
    let effective_pc_name = if pc_name.trim().is_empty() {
        "LiteTalk".to_owned()
    } else {
        pc_name.trim().chars().take(128).collect()
    };
    let effective_wifi: String = wifi_name.trim().chars().take(128).collect();
    let effective_scene = if scene == 0 { 100 } else { scene };
    call_cgi_with_ios_fallback(
        rpc,
        |state, ios| {
            let mut fields = vec![
                p::bytes(1, &base_req_for(state, ios)?),
                p::uint(2, addrs.len() as u64),
            ];
            for ep in addrs {
                let mut host_fields = vec![p::bytes(1, ep.ip.as_bytes())];
                for &port in &ep.ports {
                    host_fields.push(p::uint(2, u64::from(port)));
                }
                host_fields.push(p::uint(3, ep.ports.len() as u64));
                fields.push(p::bytes(3, &p::message(&host_fields)?));
            }
            fields.push(p::bytes(4, effective_pc_name.as_bytes()));
            fields.push(p::bytes(5, state.own_username.as_bytes()));
            fields.push(p::uint(6, u64::from(effective_scene)));
            if !effective_wifi.is_empty() {
                fields.push(p::bytes(8, effective_wifi.as_bytes()));
            }
            // Op = 1 tells WeChat server to deliver this PC receiver session to the waiting mobile device.
            fields.push(p::int32(9, 1));
            let req = p::message(&fields)?;
            Ok((
                BAK_CHAT_CREATE_QRCODE_CGI,
                Cow::Borrowed(BAK_CHAT_CREATE_QRCODE_PATH),
                req,
            ))
        },
        |state, raw| decode_bak_chat_create_qrcode_resp(raw, &state.own_username),
        before_submit,
    )
    .await
}

// ============================================================================
// 8. TopStory / 看一看 (mmwebrecommend / searchrecommendflow / findertopstoryflow)
// ============================================================================

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TopStoryCommentItem {
    pub comment_id: String,
    pub nickname: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_url: Option<String>,
    pub content: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    #[serde(default)]
    pub like_count: u32,
    #[serde(default)]
    pub is_liked: bool,
    #[serde(default)]
    pub is_mine: bool,
    #[serde(default)]
    pub create_time: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TopStoryItem {
    pub doc_id: String,
    pub title: String,
    pub summary: String,
    pub url: String,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_avatar: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub thumb_urls: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub publish_time: Option<String>,
    #[serde(default)]
    pub wow_count: u32,
    #[serde(default)]
    pub comment_count: u32,
    #[serde(default)]
    pub is_wow: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub friend_names: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub friend_avatars: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub friend_comment: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tag_label: Option<String>,
    pub item_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub object_buffer: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finder_feed: Option<FinderFeedSummary>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub comments: Vec<TopStoryCommentItem>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TopStoryReply {
    pub items: Vec<TopStoryItem>,
    #[serde(default)]
    pub next_offset: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_buffer_base64: Option<String>,
    #[serde(default)]
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub comments: Vec<TopStoryCommentItem>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub block_usernames: Vec<String>,
    #[serde(default)]
    pub block_version: u64,
}

#[derive(Debug, Clone, Default)]
pub struct TopStoryActionInput<'a> {
    pub op: &'a str,
    pub channel: Option<&'a str>,
    pub offset: Option<u32>,
    pub last_buffer_base64: Option<&'a str>,
    pub doc_id: Option<&'a str>,
    pub doc_url: Option<&'a str>,
    pub title: Option<&'a str>,
    pub content: Option<&'a str>,
    pub object_buffer: Option<&'a str>,
    pub comment_id: Option<&'a str>,
    pub reply_id: Option<&'a str>,
    pub sub_reply_id: Option<&'a str>,
    pub usernames: &'a [String],
    pub block_type: Option<u32>,
    pub version: Option<u64>,
    pub action: Option<u32>,
    pub op_type: Option<u32>,
    pub scene: Option<u32>,
}

pub fn encode_web_recommend_request(
    offset: u32,
    channel_id: u32,
    scene: u32,
    count: u32,
    search_id: &str,
    session_id: &str,
) -> Result<Vec<u8>> {
    // WebRecommendRequest (WeChat 8.0.81):
    // 1=offset, 2=h5Version, 3=isHomePage, 6=scene, 7=searchId, 8=sceneActionType,
    // 9=displayPattern, 10=extReqParams, 11=sessionId, 13=channelId, 21=count, 22=isFromClient
    let kv_net = encode_comm_kv_str("netType", "wifi")?;
    let kv_font = encode_comm_kv_str("fontSize", "1.000")?;
    let mut parts = vec![
        p::uint(1, u64::from(offset)),
        p::uint(2, u64::from(WEB_SEARCH_CLI_VERSION)),
        p::uint(3, if offset == 0 { 1 } else { 0 }),
        p::uint(6, u64::from(scene)),
    ];
    if !search_id.is_empty() {
        parts.push(p::bytes(7, search_id.as_bytes()));
    }
    parts.push(p::uint(8, 1));
    parts.push(p::uint(9, 2));
    parts.push(p::bytes(10, &kv_net));
    parts.push(p::bytes(10, &kv_font));
    if !session_id.is_empty() {
        parts.push(p::bytes(11, session_id.as_bytes()));
    }
    parts.push(p::uint(13, u64::from(channel_id)));
    parts.push(p::uint(21, u64::from(count.clamp(1, 30))));
    parts.push(boolean(22, true));
    p::message(&parts)
}

fn push_unique_topstory_item(items: &mut Vec<TopStoryItem>, item: TopStoryItem) {
    if item.title.trim().is_empty() || items.len() >= 60 {
        return;
    }
    if items.iter().any(|existing| {
        (!item.doc_id.is_empty() && existing.doc_id == item.doc_id)
            || (!item.url.is_empty() && existing.url == item.url && existing.title == item.title)
    }) {
        return;
    }
    items.push(item);
}

fn extract_topstory_json_depth(
    val: &serde_json::Value,
    default_type: &str,
    items: &mut Vec<TopStoryItem>,
    depth: u8,
) {
    if depth > 10 || items.len() >= 60 {
        return;
    }
    match val {
        serde_json::Value::String(s) => {
            let t = s.trim();
            if (t.starts_with('{') || t.starts_with('[')) && t.len() > 2 {
                if let Ok(inner) = serde_json::from_str::<serde_json::Value>(t) {
                    extract_topstory_json_depth(&inner, default_type, items, depth + 1);
                }
            }
        }
        serde_json::Value::Array(arr) => {
            for entry in arr.iter().take(60) {
                extract_topstory_json_depth(entry, default_type, items, depth + 1);
            }
        }
        serde_json::Value::Object(obj) => {
            let title = clean_search_html(
                json_str_any(obj, &["title", "docTitle", "doc_title", "name"]).unwrap_or(""),
            );
            let url = json_str_any(
                obj,
                &["docUrl", "doc_url", "url", "jumpUrl", "jump_url", "shareUrl", "contentUrl", "h5Url"],
            )
            .unwrap_or("");
            let doc_id = json_str_any(obj, &["docId", "doc_id", "id", "itemId", "articleId"])
                .unwrap_or("")
                .to_owned();
            if !title.is_empty() && (!url.is_empty() || !doc_id.is_empty()) {
                let summary = clean_search_html(
                    json_str_any(obj, &["digest", "summary", "desc", "description", "recommendReason", "reason"]).unwrap_or(""),
                );
                let source = clean_search_html(
                    json_str_any(obj, &["source", "nickName", "nickname", "author", "bizName", "accountName"]).unwrap_or("微信看一看"),
                );
                let source_avatar = non_empty_http_url(
                    json_str_any(obj, &["sourceIcon", "headImgUrl", "headimgurl", "avatarUrl"]).map(str::to_owned),
                );
                let mut thumb_urls = Vec::new();
                if let Some(u) = non_empty_http_url(
                    json_str_any(obj, &["thumbUrl", "thumb_url", "coverUrl", "cover_url", "imgUrl", "picUrl"]).map(str::to_owned),
                ) {
                    thumb_urls.push(u);
                }
                for k in ["thumbUrls", "imgUrls", "pics", "imageList"] {
                    if let Some(arr) = obj.get(k).and_then(|v| v.as_array()) {
                        for e in arr.iter().take(4) {
                            let cand = e
                                .as_str()
                                .or_else(|| e.get("url").and_then(|x| x.as_str()))
                                .or_else(|| e.get("thumbUrl").and_then(|x| x.as_str()))
                                .map(str::to_owned);
                            if let Some(u) = non_empty_http_url(cand) {
                                if !thumb_urls.contains(&u) {
                                    thumb_urls.push(u);
                                }
                            }
                        }
                    }
                }
                let mut friend_names = Vec::new();
                let mut friend_avatars = Vec::new();
                let mut friend_comment = json_str_any(obj, &["friendComment", "colikeWording", "commentWording"])
                    .map(clean_search_html)
                    .filter(|s| !s.is_empty());
                for fk in ["friendList", "colikeUsers", "wowFriends", "friends"] {
                    if let Some(arr) = obj.get(fk).and_then(|v| v.as_array()) {
                        for f in arr.iter().take(6) {
                            if let Some(n) = f.get("nickName").or_else(|| f.get("nickname")).or_else(|| f.get("name")).and_then(|x| x.as_str()) {
                                let cn = clean_search_html(n);
                                if !cn.is_empty() && !friend_names.contains(&cn) {
                                    friend_names.push(cn);
                                }
                            }
                            if let Some(av) = non_empty_http_url(
                                f.get("headImgUrl").or_else(|| f.get("avatarUrl")).and_then(|x| x.as_str()).map(str::to_owned),
                            ) {
                                if !friend_avatars.contains(&av) {
                                    friend_avatars.push(av);
                                }
                            }
                            if friend_comment.is_none() {
                                friend_comment = f
                                    .get("comment")
                                    .or_else(|| f.get("wording"))
                                    .and_then(|x| x.as_str())
                                    .map(clean_search_html)
                                    .filter(|s| !s.is_empty());
                            }
                        }
                    }
                }
                let is_wow = obj.get("isColike").or_else(|| obj.get("isWow")).or_else(|| obj.get("hasColike")).and_then(|x| x.as_bool()).unwrap_or(false)
                    || obj.get("colikeFlag").and_then(|x| x.as_u64()).unwrap_or(0) != 0;
                let object_buffer = json_str_any(obj, &["objectBuffer", "byPass", "bypass", "extInfo"]).map(str::to_owned);
                let tag_label = json_str_any(obj, &["tag", "tagText", "hotWording", "reason"]).map(clean_search_html).filter(|s| !s.is_empty());
                let publish_time = json_str_any(obj, &["date", "pubTime", "publishTime", "timeStr"]).map(str::to_owned);
                let wow_count = json_u32_any(obj, &["wowCount", "colikeCount", "likeCount", "praiseCount"]).unwrap_or(0);
                let comment_count = json_u32_any(obj, &["commentCount", "replyCount"]).unwrap_or(0);
                let mut embedded_comments = Vec::new();
                extract_topstory_comments_map(obj, &mut embedded_comments, 0);
                push_unique_topstory_item(
                    items,
                    TopStoryItem {
                        doc_id: if doc_id.is_empty() { url.to_owned() } else { doc_id },
                        title,
                        summary,
                        url: url.to_owned(),
                        source: if source.is_empty() { "微信看一看".into() } else { source },
                        source_avatar,
                        thumb_urls,
                        publish_time,
                        wow_count,
                        comment_count,
                        is_wow,
                        friend_names,
                        friend_avatars,
                        friend_comment,
                        tag_label,
                        item_type: default_type.to_owned(),
                        object_buffer,
                        finder_feed: None,
                        comments: embedded_comments,
                    },
                );
            }
            for (_, child) in obj.iter() {
                if matches!(child, serde_json::Value::Object(_) | serde_json::Value::Array(_) | serde_json::Value::String(_)) {
                    extract_topstory_json_depth(child, default_type, items, depth + 1);
                }
            }
        }
        _ => {}
    }
}

pub fn decode_web_recommend_response(raw: &[u8]) -> Result<TopStoryReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "topstory_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let next_offset = opt_u32(&f, 3)?.unwrap_or(0);
    let mut items = Vec::new();
    if let Some(json_str) = opt_str(&f, 4)? {
        if let Ok(val) = serde_json::from_str::<serde_json::Value>(json_str.trim()) {
            extract_topstory_json_depth(&val, "article", &mut items, 0);
        }
    }
    let has_more = next_offset > 0 && !items.is_empty();
    Ok(TopStoryReply {
        items,
        next_offset,
        last_buffer_base64: None,
        has_more,
        message: None,
        ..Default::default()
    })
}

fn extract_topstory_comments_json(val: &serde_json::Value, out: &mut Vec<TopStoryCommentItem>, depth: u8) {
    if depth > 4 || out.len() >= 60 {
        return;
    }
    match val {
        serde_json::Value::String(s) => {
            let t = s.trim();
            if (t.starts_with('{') || t.starts_with('[')) && t.len() <= 200_000 {
                if let Ok(inner) = serde_json::from_str::<serde_json::Value>(t) {
                    extract_topstory_comments_json(&inner, out, depth + 1);
                }
            }
        }
        serde_json::Value::Array(arr) => {
            for v in arr {
                extract_topstory_comments_json(v, out, depth + 1);
            }
        }
        serde_json::Value::Object(obj) => {
            extract_topstory_comments_map(obj, out, depth);
        }
        _ => {}
    }
}

fn extract_topstory_comments_map(obj: &serde_json::Map<String, serde_json::Value>, out: &mut Vec<TopStoryCommentItem>, depth: u8) {
    if depth > 4 || out.len() >= 60 {
        return;
    }
    for key in ["comments", "commentList", "replyList", "hotCommentList", "friendCommentList"] {
        if let Some(arr) = obj.get(key).and_then(|x| x.as_array()) {
            for c in arr {
                let Some(cm) = c.as_object() else { continue };
                let content = json_str_any(cm, &["content", "comment", "text", "wording"])
                    .map(clean_search_html)
                    .unwrap_or_default();
                if content.is_empty() {
                    continue;
                }
                let comment_id = json_str_any(cm, &["commentId", "replyId", "id"])
                    .unwrap_or("")
                    .to_owned();
                let nickname = json_str_any(cm, &["nickName", "nickname", "userName", "authorName"])
                    .map(clean_search_html)
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "微信朋友".into());
                let avatar_url = json_str_any(cm, &["headImgUrl", "headUrl", "avatar", "avatarUrl"])
                    .map(str::to_owned)
                    .and_then(|s| non_empty_http_url(Some(s)));
                let reply_to = json_str_any(cm, &["replyNickName", "toNickName", "replyTo"])
                    .map(clean_search_html)
                    .filter(|s| !s.is_empty());
                let like_count = json_u32_any(cm, &["likeCount", "praiseCount", "likeNum"]).unwrap_or(0);
                let is_liked = cm.get("isLiked").or_else(|| cm.get("isPraise")).and_then(|x| x.as_bool()).unwrap_or(false)
                    || cm.get("likeFlag").and_then(|x| x.as_u64()).unwrap_or(0) != 0;
                let is_mine = cm.get("isSelf").or_else(|| cm.get("isMine")).and_then(|x| x.as_bool()).unwrap_or(false);
                let create_time = json_u32_any(cm, &["createTime", "time", "publishTime"]).unwrap_or(0);
                let id_final = if comment_id.is_empty() {
                    format!("tc_{}_{}", out.len(), content.len())
                } else {
                    comment_id
                };
                if !out.iter().any(|x| x.comment_id == id_final && x.content == content) {
                    out.push(TopStoryCommentItem {
                        comment_id: id_final,
                        nickname,
                        avatar_url,
                        content,
                        reply_to,
                        like_count,
                        is_liked,
                        is_mine,
                        create_time,
                    });
                }
            }
        }
    }
    for (_, child) in obj.iter() {
        if matches!(child, serde_json::Value::Object(_) | serde_json::Value::Array(_)) {
            extract_topstory_comments_json(child, out, depth + 1);
        }
    }
}

pub fn encode_recommend_feeds_v2_req(
    state: &AccountState,
    ios: bool,
    scene: u32,
    buf: Option<&[u8]>,
) -> Result<Vec<u8>> {
    // WeChat 8.0.81 GetRecommendFeedsReq (CGI 4326):
    // 1=baseRequest, 2=scene, 3=buffer
    let mut fields = vec![
        p::bytes(1, &base_req_for(state, ios)?),
        p::uint(2, u64::from(scene.max(1))),
    ];
    if let Some(b) = buf.filter(|x| !x.is_empty()) {
        fields.push(p::bytes(3, b));
    }
    p::message(&fields)
}

pub fn decode_recommend_feeds_v2_resp(raw: &[u8]) -> Result<TopStoryReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "biz_recommend_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    for card_raw in repeated_bytes(&f, 2) {
        let Ok(cf) = p::decode(card_raw) else { continue };
        let card_wording = opt_str(&cf, 9).ok().flatten().map(|s| clean_search_html(&s)).filter(|s| !s.is_empty());
        let card_tag = p::optional_data(&cf, 10)
            .ok()
            .flatten()
            .and_then(|tb| p::decode(tb).ok())
            .and_then(|tf| opt_str(&tf, 1).ok().flatten())
            .map(|s| clean_search_html(&s))
            .filter(|s| !s.is_empty());
        let card_avatars: Vec<String> = repeated_bytes(&cf, 12)
            .into_iter()
            .filter_map(|b| std::str::from_utf8(b).ok())
            .filter_map(|s| non_empty_http_url(Some(s.to_owned())))
            .collect();
        let canvas_buf = opt_str(&cf, 13).ok().flatten().filter(|s| !s.is_empty());
        let card_id = opt_str(&cf, 5).ok().flatten().unwrap_or_default();

        for item_raw in repeated_bytes(&cf, 2) {
            let Ok(itf) = p::decode(item_raw) else { continue };
            let (biz_user, biz_nick, biz_icon) = p::optional_data(&itf, 1)
                .ok()
                .flatten()
                .and_then(|bb| p::decode(bb).ok())
                .map(|bf| {
                    (
                        opt_str(&bf, 1).ok().flatten().unwrap_or_default(),
                        opt_str(&bf, 2).ok().flatten().unwrap_or_default(),
                        non_empty_http_url(opt_str(&bf, 3).ok().flatten()),
                    )
                })
                .unwrap_or_default();
            let Some(im_raw) = opt_bytes(&itf, 2).ok().flatten() else { continue };
            let Ok(imf) = p::decode(im_raw) else { continue };
            let title = clean_search_html(&opt_str(&imf, 1).ok().flatten().unwrap_or_default());
            let digest = clean_search_html(&opt_str(&imf, 2).ok().flatten().unwrap_or_default());
            let content_url = opt_str(&imf, 3).ok().flatten().unwrap_or_default();
            let mut thumbs = Vec::new();
            for t_tag in [4u32, 5, 6] {
                if let Some(u) = non_empty_http_url(opt_str(&imf, t_tag).ok().flatten()) {
                    if !thumbs.contains(&u) {
                        thumbs.push(u);
                    }
                }
            }
            if let Ok(Some(pic_raw)) = p::optional_data(&imf, 11) {
                if let Ok(pf) = p::decode(pic_raw) {
                    for pb in repeated_bytes(&pf, 2) {
                        if let Ok(ps) = std::str::from_utf8(pb) {
                            if let Some(u) = non_empty_http_url(Some(ps.to_owned())) {
                                if !thumbs.contains(&u) {
                                    thumbs.push(u);
                                }
                            }
                        }
                    }
                }
            }
            if title.is_empty() {
                continue;
            }
            let item_wording = opt_str(&itf, 6).ok().flatten().map(|s| clean_search_html(&s)).filter(|s| !s.is_empty());
            let item_tag = p::optional_data(&itf, 8)
                .ok()
                .flatten()
                .and_then(|tb| p::decode(tb).ok())
                .and_then(|tf| opt_str(&tf, 1).ok().flatten())
                .map(|s| clean_search_html(&s))
                .filter(|s| !s.is_empty());
            let item_canvas = opt_str(&itf, 10).ok().flatten().filter(|s| !s.is_empty());
            let create_time = opt_u32(&imf, 8).ok().flatten().unwrap_or(0);
            let show_type = opt_u32(&imf, 7).ok().flatten().unwrap_or(0);
            let source = if !biz_nick.is_empty() {
                biz_nick
            } else if !biz_user.is_empty() {
                biz_user
            } else {
                "公众号精选".into()
            };
            let doc_id = if !content_url.is_empty() {
                content_url.clone()
            } else if !card_id.is_empty() {
                card_id.clone()
            } else {
                title.clone()
            };
            push_unique_topstory_item(
                &mut items,
                TopStoryItem {
                    doc_id,
                    title,
                    summary: if !digest.is_empty() { digest } else { item_wording.or_else(|| card_wording.clone()).unwrap_or_default() },
                    url: content_url,
                    source,
                    source_avatar: biz_icon,
                    thumb_urls: thumbs,
                    publish_time: (create_time > 0).then(|| create_time.to_string()),
                    friend_avatars: card_avatars.clone(),
                    tag_label: item_tag.or_else(|| card_tag.clone()).or_else(|| Some("公众号精选".into())),
                    item_type: if show_type == 5 { "video".into() } else { "article".into() },
                    object_buffer: item_canvas.or_else(|| canvas_buf.clone()),
                    ..Default::default()
                },
            );
        }
    }
    let next_buf = opt_bytes(&f, 5)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b));
    let has_more = next_buf.is_some() && !items.is_empty();
    Ok(TopStoryReply {
        items,
        next_offset: 0,
        last_buffer_base64: next_buf,
        has_more,
        message: None,
        ..Default::default()
    })
}

pub fn encode_get_colike_block_list_req(block_type: u32, offset: u32, version: u64) -> Result<Vec<u8>> {
    // WeChat 8.0.81 GetColikeBlockListRequest (CGI 2748):
    // 1=type (1=hide/不看他, 3=block/不让他看), 2=offset, 3=version
    p::message(&[
        p::uint(1, u64::from(block_type)),
        p::uint(2, u64::from(offset)),
        p::uint(3, version),
    ])
}

pub fn decode_get_colike_block_list_resp(raw: &[u8]) -> Result<(Vec<String>, bool, u64, u32)> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "colike_block_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut usernames = Vec::new();
    for ib in repeated_bytes(&f, 2) {
        if let Ok(it) = p::decode(ib) {
            if let Some(u) = opt_str(&it, 1)?.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty()) {
                if !usernames.contains(&u) {
                    usernames.push(u);
                }
            }
        }
    }
    let continue_flag = opt_u32(&f, 3)?.unwrap_or(0) != 0;
    let version = opt_u64(&f, 6)?.unwrap_or(0);
    let next_offset = opt_u32(&f, 7)?.unwrap_or(usernames.len() as u32);
    Ok((usernames, continue_flag, version, next_offset))
}

pub fn encode_colike_block_req(action: u32, usernames: &[String]) -> Result<Vec<u8>> {
    // WeChat 8.0.81 ColikeBlockRequest (CGI 2859):
    // 1=repeated ColikeBlockRequest_Item (1=action, 2=username)
    let mut items = Vec::new();
    for raw in usernames {
        let u = raw.trim();
        if u.is_empty() {
            continue;
        }
        let item = p::message(&[p::uint(1, u64::from(action)), p::bytes(2, u.as_bytes())])?;
        items.push(p::bytes(1, &item));
    }
    ensure!(!items.is_empty(), "missing_colike_usernames");
    p::message(&items)
}

pub fn encode_search_recommend_flow_req(
    base_req: &[u8],
    scene: u32,
    last_buf: Option<&[u8]>,
    direction: u32,
) -> Result<Vec<u8>> {
    // SearchRecommendFlowReq (CGI 8325): 1=baseRequest, 2=scene, 4=lastBuffer, 5=direction
    let mut fields = vec![
        p::bytes(1, base_req),
        p::uint(2, u64::from(scene)),
        p::uint(5, u64::from(direction)),
    ];
    if let Some(lb) = last_buf.filter(|b| !b.is_empty()) {
        fields.push(p::bytes(4, lb));
    }
    p::message(&fields)
}

pub fn decode_search_recommend_flow_resp(raw: &[u8]) -> Result<TopStoryReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "topstory_flow_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    for ib in repeated_bytes(&f, 2) {
        let Ok(it) = p::decode(ib) else { continue };
        let item_id = opt_str(&it, 6).ok().flatten().unwrap_or_default();
        let top_text = opt_str(&it, 5).ok().flatten().filter(|s| !s.trim().is_empty());
        let tail_text = opt_str(&it, 4).ok().flatten().filter(|s| !s.trim().is_empty());
        let ext_info = opt_str(&it, 7).ok().flatten();
        // LiteAppInfo -> ArticleInfo (tag 2 -> tag 3: 1=url, 2=title, 3=nickname)
        if let Ok(Some(lb)) = p::optional_data(&it, 2) {
            if let Ok(lf) = p::decode(lb) {
                if let Ok(Some(ab)) = p::optional_data(&lf, 3) {
                    if let Ok(af) = p::decode(ab) {
                        let url = opt_str(&af, 1).ok().flatten().unwrap_or_default();
                        let title = clean_search_html(&opt_str(&af, 2).ok().flatten().unwrap_or_default());
                        let nick = clean_search_html(&opt_str(&af, 3).ok().flatten().unwrap_or_default());
                        if !title.is_empty() {
                            push_unique_topstory_item(
                                &mut items,
                                TopStoryItem {
                                    doc_id: if item_id.is_empty() { url.clone() } else { item_id.clone() },
                                    title,
                                    summary: tail_text.clone().unwrap_or_default(),
                                    url,
                                    source: if nick.is_empty() { "微信看一看".into() } else { nick },
                                    tag_label: top_text.clone(),
                                    item_type: "article".into(),
                                    object_buffer: ext_info.clone(),
                                    ..Default::default()
                                },
                            );
                        }
                    }
                }
            }
        }
        // FinderInfo (tag 1: 1=exportId, 2=extInfo)
        if let Ok(Some(fb)) = p::optional_data(&it, 1) {
            if let Ok(ff) = p::decode(fb) {
                let export_id = opt_str(&ff, 1).ok().flatten().unwrap_or_default();
                let ext = opt_str(&ff, 2).ok().flatten().unwrap_or_default();
                let mut title = String::new();
                let mut nick = String::new();
                let mut cover = None;
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(ext.trim()) {
                    extract_topstory_json_depth(&val, "video", &mut items, 0);
                    title = val.get("title").or_else(|| val.get("description")).and_then(|x| x.as_str()).unwrap_or("").to_owned();
                    nick = val.get("nickname").and_then(|x| x.as_str()).unwrap_or("").to_owned();
                    cover = non_empty_http_url(val.get("coverUrl").and_then(|x| x.as_str()).map(str::to_owned));
                }
                if !export_id.is_empty() && !title.is_empty() {
                    push_unique_topstory_item(
                        &mut items,
                        TopStoryItem {
                            doc_id: if item_id.is_empty() { export_id } else { item_id },
                            title: clean_search_html(&title),
                            summary: tail_text.unwrap_or_default(),
                            url: String::new(),
                            source: if nick.is_empty() { "视频号".into() } else { nick },
                            thumb_urls: cover.into_iter().collect(),
                            tag_label: top_text,
                            item_type: "video".into(),
                            object_buffer: Some(ext),
                            ..Default::default()
                        },
                    );
                }
            }
        }
    }
    let last_buf = opt_bytes(&f, 3)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b));
    let has_more = opt_u32(&f, 4)?.unwrap_or(0) != 0 && last_buf.is_some();
    Ok(TopStoryReply {
        items,
        next_offset: 0,
        last_buffer_base64: last_buf,
        has_more,
        message: None,
        ..Default::default()
    })
}

pub fn encode_finder_topstory_flow_req(
    state: &AccountState,
    ios: bool,
    last_buf: Option<&[u8]>,
    pull_type: u32,
    tab_type: u32,
) -> Result<Vec<u8>> {
    // FinderTopStoryFlowReq (CGI 7017):
    // 1=baseRequest, 2=finderBasereq, 3=lastBuffer, 6=pullType, 11=tabType
    let fbase = encode_finder_base_req(138)?;
    let mut fields = vec![
        p::bytes(1, &base_req_for(state, ios)?),
        p::bytes(2, &fbase),
        p::uint(6, u64::from(pull_type)),
        p::uint(11, u64::from(tab_type)),
    ];
    if let Some(lb) = last_buf.filter(|b| !b.is_empty()) {
        fields.push(p::bytes(3, lb));
    }
    p::message(&fields)
}

pub fn decode_finder_topstory_flow_resp(raw: &[u8]) -> Result<TopStoryReply> {
    ensure!(raw.len() <= MAX_MESSAGE_BYTES, "finder_topstory_too_large");
    let f = p::decode(raw)?;
    check_base_response(ExtensionService::Ecosystem, &f)?;
    let mut items = Vec::new();
    for ob in repeated_bytes(&f, 2) {
        if let Some(feed) = decode_finder_object(ob) {
            let title = if !feed.description.is_empty() {
                feed.description.clone()
            } else {
                feed.nickname.clone()
            };
            let url = feed.media_url.clone().or_else(|| feed.cover_url.clone()).unwrap_or_default();
            push_unique_topstory_item(
                &mut items,
                TopStoryItem {
                    doc_id: feed.object_id.clone(),
                    title,
                    summary: format!("{} · 点赞 {} · 评论 {}", feed.nickname, feed.like_count, feed.comment_count),
                    url,
                    source: if feed.nickname.is_empty() { "视频号".into() } else { feed.nickname.clone() },
                    source_avatar: feed.avatar_url.clone(),
                    thumb_urls: feed.cover_url.clone().into_iter().collect(),
                    wow_count: feed.like_count,
                    comment_count: feed.comment_count,
                    is_wow: feed.liked_by_me,
                    item_type: "video".into(),
                    finder_feed: Some(feed),
                    ..Default::default()
                },
            );
        }
    }
    let last_buf = opt_bytes(&f, 3)?.filter(|b| !b.is_empty()).map(|b| STANDARD.encode(b));
    let has_more = opt_u32(&f, 4)?.unwrap_or(0) != 0 && last_buf.is_some();
    Ok(TopStoryReply {
        items,
        next_offset: 0,
        last_buffer_base64: last_buf,
        has_more,
        message: None,
        ..Default::default()
    })
}

pub async fn topstory_action_guarded<F: Fn() -> Result<()>>(
    rpc: &ExtensionRpcSession,
    input: TopStoryActionInput<'_>,
    before_submit: F,
) -> Result<TopStoryReply> {
    let op = input.op.trim();
    let offset = input.offset.unwrap_or(0);
    let last_buf = input
        .last_buffer_base64
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| STANDARD.decode(s).ok())
        .filter(|b| !b.is_empty());
    let ts = wechat_protocol::wire::unix_time().unwrap_or(1);
    let search_id = format!("ts-{ts}-{offset}");
    let session_id = format!("tss-{ts}");

    match op {
        "video" | "videos" => {
            let lb_clone = last_buf.clone();
            let pull_type = if last_buf.is_some() { 2 } else { 0 };
            let mut reply = call_cgi_with_ios_fallback(
                rpc,
                move |state, ios| {
                    let req = encode_finder_topstory_flow_req(state, ios, lb_clone.as_deref(), pull_type, 0)?;
                    Ok((TOPSTORY_FINDER_FLOW_CGI, Cow::Borrowed(TOPSTORY_FINDER_FLOW_PATH), req))
                },
                |_, raw| decode_finder_topstory_flow_resp(raw),
                &before_submit,
            )
            .await
            .unwrap_or_default();
            if reply.items.is_empty() {
                if let Ok(flow) = call_cgi_ios_first(
                    rpc,
                    move |state, ios| {
                        let req = encode_search_recommend_flow_req(&base_req_for(state, ios)?, 53, last_buf.as_deref(), 1)?;
                        Ok((TOPSTORY_RECOMMEND_FLOW_CGI, Cow::Borrowed(TOPSTORY_RECOMMEND_FLOW_PATH), req))
                    },
                    |_, raw| decode_search_recommend_flow_resp(raw),
                    &before_submit,
                )
                .await
                {
                    for item in flow.items {
                        push_unique_topstory_item(&mut reply.items, item);
                    }
                    if reply.last_buffer_base64.is_none() {
                        reply.last_buffer_base64 = flow.last_buffer_base64;
                        reply.has_more = flow.has_more;
                    }
                }
            }
            Ok(reply)
        }
        "biz_recommend" => {
            let lb = last_buf.clone();
            call_cgi_ios_first(
                rpc,
                move |state, ios| {
                    let req = encode_recommend_feeds_v2_req(state, ios, 1, lb.as_deref())?;
                    Ok((TOPSTORY_BIZ_RECOMMEND_CGI, Cow::Borrowed(TOPSTORY_BIZ_RECOMMEND_PATH), req))
                },
                |_, raw| decode_recommend_feeds_v2_resp(raw),
                &before_submit,
            )
            .await
        }
        "friends" | "recommend" | "feed" => {
            let is_friends = op == "friends";
            let candidates: &[(u32, u32)] = if is_friends {
                &[(100202, 21), (200, 21), (100202, 22)]
            } else {
                &[(100201, 21), (100, 21), (110, 21)]
            };
            let mut merged = TopStoryReply::default();
            let mut last_err: Option<anyhow::Error> = None;
            for &(channel_id, scene) in candidates {
                let sid = search_id.clone();
                let sess = session_id.clone();
                match call_cgi_ios_first(
                    rpc,
                    move |_, _| {
                        let req = encode_web_recommend_request(offset, channel_id, scene, 15, &sid, &sess)?;
                        Ok((TOPSTORY_WEB_RECOMMEND_CGI, Cow::Borrowed(TOPSTORY_WEB_RECOMMEND_PATH), req))
                    },
                    |_, raw| decode_web_recommend_response(raw),
                    &before_submit,
                )
                .await
                {
                    Ok(resp) => {
                        for item in resp.items {
                            push_unique_topstory_item(&mut merged.items, item);
                        }
                        merged.next_offset = resp.next_offset.max(offset.saturating_add(15));
                        merged.has_more = resp.has_more || !merged.items.is_empty();
                        if !merged.items.is_empty() {
                            break;
                        }
                    }
                    Err(e) => last_err = Some(e),
                }
            }
            if merged.items.is_empty() {
                let lb = last_buf.clone();
                let flow_scene = if is_friends { 103 } else { 53 };
                if let Ok(flow) = call_cgi_ios_first(
                    rpc,
                    move |state, ios| {
                        let req = encode_search_recommend_flow_req(&base_req_for(state, ios)?, flow_scene, lb.as_deref(), 1)?;
                        Ok((TOPSTORY_RECOMMEND_FLOW_CGI, Cow::Borrowed(TOPSTORY_RECOMMEND_FLOW_PATH), req))
                    },
                    |_, raw| decode_search_recommend_flow_resp(raw),
                    &before_submit,
                )
                .await
                {
                    for item in flow.items {
                        push_unique_topstory_item(&mut merged.items, item);
                    }
                    merged.last_buffer_base64 = flow.last_buffer_base64;
                    merged.has_more = flow.has_more;
                }
            }
            if merged.items.is_empty() && !is_friends {
                let lb = last_buf.clone();
                if let Ok(biz) = call_cgi_ios_first(
                    rpc,
                    move |state, ios| {
                        let req = encode_recommend_feeds_v2_req(state, ios, 1, lb.as_deref())?;
                        Ok((TOPSTORY_BIZ_RECOMMEND_CGI, Cow::Borrowed(TOPSTORY_BIZ_RECOMMEND_PATH), req))
                    },
                    |_, raw| decode_recommend_feeds_v2_resp(raw),
                    &before_submit,
                )
                .await
                {
                    for item in biz.items {
                        push_unique_topstory_item(&mut merged.items, item);
                    }
                    merged.last_buffer_base64 = biz.last_buffer_base64;
                    merged.has_more = biz.has_more;
                }
            }
            if merged.items.is_empty() {
                if let Some(err) = last_err {
                    return Err(err);
                }
            }
            Ok(merged)
        }
        "wow" => {
            let doc_id = input.doc_id.unwrap_or("").trim().to_owned();
            let obj_buf = input.object_buffer.unwrap_or("").trim().to_owned();
            let doc_url = input.doc_url.unwrap_or("").trim().to_owned();
            let title = input.title.unwrap_or("").trim().to_owned();
            let comment = input.content.unwrap_or("").trim().to_owned();
            ensure!(!doc_id.is_empty() || !doc_url.is_empty(), "missing_topstory_doc");
            let req_id = format!("wow-{ts}");
            let eff_buf = if !obj_buf.is_empty() {
                obj_buf
            } else {
                serde_json::json!({ "docId": doc_id, "docUrl": doc_url, "title": title }).to_string()
            };
            call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let req = p::message(&[
                        p::uint(1, u64::from(ts)),
                        p::bytes(2, eff_buf.as_bytes()),
                        p::bytes(3, comment.as_bytes()),
                        p::bytes(4, req_id.as_bytes()),
                    ])?;
                    Ok((TOPSTORY_COLIKE_POST_CGI, Cow::Borrowed(TOPSTORY_COLIKE_POST_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)?;
                    Ok(TopStoryReply {
                        message: Some("已同步到看一看「在看」".into()),
                        ..Default::default()
                    })
                },
                &before_submit,
            )
            .await
        }
        "comment" => {
            let doc_id = input.doc_id.unwrap_or("").trim().to_owned();
            let content = input.content.unwrap_or("").trim().to_owned();
            let doc_url = input.doc_url.unwrap_or("").trim().to_owned();
            let title = input.title.unwrap_or("").trim().to_owned();
            let reply_id = input.reply_id.unwrap_or("").trim().to_owned();
            let sub_reply_id = input.sub_reply_id.unwrap_or("").trim().to_owned();
            ensure!(!doc_id.is_empty() && !content.is_empty(), "missing_comment_params");
            let req_id = format!("tsc-{ts}");
            let scene = input.scene.unwrap_or(21);
            call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let mut fields = vec![
                        p::bytes(1, req_id.as_bytes()),
                        p::bytes(2, doc_id.as_bytes()),
                        p::bytes(3, content.as_bytes()),
                    ];
                    if !reply_id.is_empty() {
                        fields.push(p::bytes(4, reply_id.as_bytes()));
                    }
                    if !sub_reply_id.is_empty() {
                        fields.push(p::bytes(5, sub_reply_id.as_bytes()));
                    }
                    fields.push(p::bytes(6, doc_url.as_bytes()));
                    fields.push(p::bytes(7, title.as_bytes()));
                    fields.push(p::bytes(8, search_id.as_bytes()));
                    fields.push(p::uint(9, u64::from(scene)));
                    fields.push(p::uint(13, 1));
                    let req = p::message(&fields)?;
                    Ok((TOPSTORY_POST_COMMENT_CGI, Cow::Borrowed(TOPSTORY_POST_COMMENT_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)?;
                    let comment_id = opt_str(&f, 2).ok().flatten().filter(|s| !s.is_empty());
                    Ok(TopStoryReply {
                        message: Some(comment_id.unwrap_or_else(|| "评论已发送".into())),
                        ..Default::default()
                    })
                },
                &before_submit,
            )
            .await
        }
        "comment_list" => {
            let doc_id = input.doc_id.unwrap_or("").trim().to_owned();
            let doc_url = input.doc_url.unwrap_or("").trim().to_owned();
            ensure!(!doc_id.is_empty() || !doc_url.is_empty(), "missing_topstory_doc");
            let mut comments = Vec::new();
            let sid = search_id.clone();
            let sess = session_id.clone();
            if let Ok(raw_reply) = call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let kv_doc = encode_comm_kv_str("docId", &doc_id)?;
                    let kv_url = encode_comm_kv_str("docUrl", &doc_url)?;
                    let mut parts = vec![
                        p::uint(1, u64::from(offset)),
                        p::uint(2, u64::from(WEB_SEARCH_CLI_VERSION)),
                        p::uint(6, 21),
                        p::bytes(7, sid.as_bytes()),
                        p::uint(8, 1),
                        p::bytes(10, &kv_doc),
                        p::bytes(10, &kv_url),
                        p::bytes(11, sess.as_bytes()),
                        p::uint(13, 100202),
                        p::uint(21, 20),
                        boolean(22, true),
                    ];
                    let req = p::message(&parts)?;
                    Ok((TOPSTORY_WEB_RECOMMEND_CGI, Cow::Borrowed(TOPSTORY_WEB_RECOMMEND_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)?;
                    let mut out = Vec::new();
                    if let Some(js) = opt_str(&f, 4)? {
                        if let Ok(val) = serde_json::from_str::<serde_json::Value>(js.trim()) {
                            extract_topstory_comments_json(&val, &mut out, 0);
                        }
                    }
                    Ok(out)
                },
                &before_submit,
            )
            .await
            {
                comments = raw_reply;
            }
            Ok(TopStoryReply {
                comments,
                ..Default::default()
            })
        }
        "get_colike_block_list" => {
            let block_type = input.block_type.unwrap_or(1);
            let version = input.version.unwrap_or(0);
            call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let req = encode_get_colike_block_list_req(block_type, offset, version)?;
                    Ok((TOPSTORY_GET_COLIKE_BLOCK_LIST_CGI, Cow::Borrowed(TOPSTORY_GET_COLIKE_BLOCK_LIST_PATH), req))
                },
                |_, raw| {
                    let (usernames, has_more, ver, next_off) = decode_get_colike_block_list_resp(raw)?;
                    Ok(TopStoryReply {
                        block_usernames: usernames,
                        block_version: ver,
                        next_offset: next_off,
                        has_more,
                        ..Default::default()
                    })
                },
                &before_submit,
            )
            .await
        }
        "set_colike_block" => {
            let action = input.action.unwrap_or(1);
            let users: Vec<String> = input
                .usernames
                .iter()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .collect();
            ensure!(!users.is_empty(), "missing_colike_usernames");
            call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let req = encode_colike_block_req(action, &users)?;
                    Ok((TOPSTORY_COLIKE_BLOCK_CGI, Cow::Borrowed(TOPSTORY_COLIKE_BLOCK_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)?;
                    Ok(TopStoryReply {
                        message: Some("看一看隐私名单已更新".into()),
                        ..Default::default()
                    })
                },
                &before_submit,
            )
            .await
        }
        "set_comment" => {
            let doc_id = input.doc_id.unwrap_or("").trim().to_owned();
            let comment_id = input.comment_id.unwrap_or("").trim().to_owned();
            ensure!(!doc_id.is_empty() && !comment_id.is_empty(), "missing_set_comment_params");
            let op_type = input.op_type.unwrap_or(1);
            let req_id = format!("tssc-{ts}");
            call_cgi_ios_first(
                rpc,
                move |_, _| {
                    let req = p::message(&[
                        p::bytes(1, doc_id.as_bytes()),
                        p::bytes(2, comment_id.as_bytes()),
                        p::uint(3, u64::from(op_type)),
                        p::bytes(4, req_id.as_bytes()),
                        p::uint(6, 21),
                        p::bytes(7, search_id.as_bytes()),
                    ])?;
                    Ok((TOPSTORY_SET_COMMENT_CGI, Cow::Borrowed(TOPSTORY_SET_COMMENT_PATH), req))
                },
                |_, raw| {
                    let f = p::decode(raw)?;
                    check_base_response(ExtensionService::Ecosystem, &f)?;
                    Ok(TopStoryReply {
                        message: Some("操作成功".into()),
                        ..Default::default()
                    })
                },
                &before_submit,
            )
            .await
        }
        "dislike" => {
            let doc_id = input.doc_id.unwrap_or("").trim().to_owned();
            if !doc_id.is_empty() {
                let did = doc_id.clone();
                let _ = call_cgi_ios_first(
                    rpc,
                    move |state, ios| {
                        let req = p::message(&[
                            p::bytes(1, &base_req_for(state, ios)?),
                            p::bytes(2, did.as_bytes()),
                            p::uint(3, 21),
                        ])?;
                        Ok((TOPSTORY_CLOSE_RECOMMEND_CGI, Cow::Borrowed(TOPSTORY_CLOSE_RECOMMEND_PATH), req))
                    },
                    |_, raw| {
                        let f = p::decode(raw)?;
                        check_base_response(ExtensionService::Ecosystem, &f)?;
                        Ok(())
                    },
                    &before_submit,
                )
                .await;
            }
            Ok(TopStoryReply {
                message: Some("已减少此类推荐".into()),
                ..Default::default()
            })
        }
        _ => anyhow::bail!("unsupported_topstory_op:{op}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn biz_profile_and_text_status_and_migration_roundtrip() {
        let state = crate::pb_helpers::test_account_state();
        assert!(!encode_biz_profile_v2_req(&state, "gh_test", &[], 10).unwrap().is_empty());
        assert!(!encode_mod_text_status(&state, "1010", "Coding", false, None).unwrap().is_empty());

        assert_eq!(BIZ_PROFILE_V2_CGI, 2899);
        assert_eq!(ACCOUNT_WEB_SEARCH_CGI, 13348);
        assert_eq!(TING_DISCOVER_CGI, 11780);
        assert_eq!(FINDER_SEARCH_CGI, 3820);
        assert_eq!(FINDER_FAV_CGI, 3515);
        assert_eq!(WERUN_RANK_CGI, 1043);
        assert_eq!(CARD_PACK_LIST_CGI, 1054);

        let base_ok = p::message(&[p::int32(1, 0)]).unwrap();
        let comm_base = p::message(&[p::uint(3, 1700000000)]).unwrap();
        let detail = p::message(&[
            p::bytes(1, b"Article 1"),
            p::bytes(2, b"Digest"),
            p::uint(4, 0),
            p::bytes(5, b"https://mp.weixin.qq.com/s/abc"),
            p::bytes(7, b"https://mmbiz.qpic.cn/cover.jpg"),
            p::bytes(8, b"https://mmbiz.qpic.cn/cover11.jpg"),
            p::bytes(9, b"https://mmbiz.qpic.cn/cover2351.jpg"),
            p::uint(10, 0),
            p::bytes(22, b"AuthorA"),
            p::bytes(67, &p::message(&[p::uint(1, 74000), p::uint(2, 205)]).unwrap()),
        ])
        .unwrap();
        let app_base = p::message(&[p::uint(1, 9001), p::uint(2, 1700000000)]).unwrap();
        let app_msg = p::message(&[p::bytes(1, &app_base), p::bytes(2, &detail)]).unwrap();
        let msg = p::message(&[p::bytes(1, &comm_base), p::bytes(6, &app_msg)]).unwrap();
        let paging = p::message(&[p::bytes(1, b"next_off"), p::uint(2, 0)]).unwrap();
        let msg_list = p::message(&[p::bytes(1, &msg), p::bytes(5, &paging)]).unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(
                2,
                &p::message(&[p::uint(5, 1)]).unwrap(),
            ),
            p::bytes(
                3,
                &p::message(&[
                    p::uint(3, 1),
                    p::bytes(5, "7个朋友关注".as_bytes()),
                    p::bytes(8, "看雪学苑".as_bytes()),
                ])
                .unwrap(),
            ),
            p::bytes(4, &msg_list),
            p::bytes(
                7,
                &p::message(&[p::bytes(
                    1,
                    &p::message(&[
                        p::bytes(
                            4,
                            &p::message(&[
                                p::uint(1, 10),
                                p::uint(2, 0),
                                p::bytes(3, "精选干货".as_bytes()),
                                p::bytes(
                                    6,
                                    &p::message(&[
                                        p::uint(1, 11),
                                        p::uint(2, 2),
                                        p::bytes(3, "官网".as_bytes()),
                                        p::bytes(5, b"https://www.kanxue.com"),
                                    ])
                                    .unwrap(),
                                ),
                            ])
                            .unwrap(),
                        ),
                        p::bytes(
                            4,
                            &p::message(&[
                                p::uint(1, 12),
                                p::uint(2, 1),
                                p::bytes(3, "登录看雪".as_bytes()),
                                p::bytes(4, b"LOGIN_KEY"),
                            ])
                            .unwrap(),
                        ),
                    ])
                    .unwrap(),
                )])
                .unwrap(),
            ),
        ])
        .unwrap();
        let mut biz = decode_biz_profile_v2_resp(&resp, "gh_test").unwrap();
        assert_eq!(biz.service_type, 1);
        assert_eq!(biz.friend_subscribe_str.as_deref(), Some("7个朋友关注"));
        assert_eq!(biz.nickname.as_deref(), Some("看雪学苑"));
        assert_eq!(biz.menu_buttons.len(), 2);
        assert_eq!(biz.menu_buttons[0].sub_buttons.len(), 1);
        assert_eq!(biz.menu_buttons[0].sub_buttons[0].value, "https://www.kanxue.com");
        assert_eq!(biz.articles.len(), 1);
        assert_eq!(biz.articles[0].title, "Article 1");
        assert_eq!(biz.articles[0].content_url, "https://mp.weixin.qq.com/s/abc");
        assert_eq!(biz.articles[0].cover_url.as_deref(), Some("https://mmbiz.qpic.cn/cover2351.jpg"));
        assert_eq!(biz.articles[0].cover_url_square.as_deref(), Some("https://mmbiz.qpic.cn/cover11.jpg"));
        assert_eq!(biz.articles[0].read_num, 74000);
        assert_eq!(biz.articles[0].like_num, 205);
        assert_eq!(biz.articles[0].group_id, 9001);
        assert_eq!(biz.articles[0].author.as_deref(), Some("AuthorA"));
        assert_eq!(biz.articles[0].create_time, 1700000000);
        assert!(biz.has_more);

        let contact_item = p::message(&[
            p::bytes(2, &sk_string("兴业银行").unwrap()),
            p::bytes(19, "福建".as_bytes()),
            p::bytes(20, "福州".as_bytes()),
            p::bytes(21, "兴业银行简介".as_bytes()),
            p::uint(24, 24),
            p::bytes(25, "兴业银行股份有限公司".as_bytes()),
            p::bytes(39, b"https://wx.qlogo.cn/biz_big"),
        ])
        .unwrap();
        let gc_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(3, &contact_item)]).unwrap();
        apply_biz_contact_enrichment(&gc_resp, &mut biz).unwrap();
        assert_eq!(biz.region.as_deref(), Some("福建 福州"));
        assert_eq!(biz.signature.as_deref(), Some("兴业银行简介"));
        assert_eq!(biz.verify_info.as_deref(), Some("兴业银行股份有限公司"));
        assert!(biz.is_verified);
        assert_eq!(biz.brand_icon_url.as_deref(), Some("https://wx.qlogo.cn/biz_big"));

        // Verify WebSearchRequest has no BaseRequest (tag 1 is varint 0)
        let ws = encode_web_search_request("swift", 0, 3, "sid", "sess").unwrap();
        assert_eq!(opt_u32(&p::decode(&ws).unwrap(), 1).unwrap(), Some(0));

        // Verify TextStatus StatusExtInfo roundtrip & icon-only decoding never leaks base64
        let ts_req = encode_mod_text_status(&state, "1010", "Coding", false, None).unwrap();
        let ts_f = p::decode(&ts_req).unwrap();
        assert_eq!(opt_u32(&ts_f, 5).unwrap(), Some(0));
        let ext_b64 = opt_str(&ts_f, 2).unwrap().unwrap();
        let (ic, _, desc, _) = decode_status_ext_info(&ext_b64);
        assert_eq!(ic, "1010");
        assert_eq!(desc, "Coding");

        let icon_only_ext = STANDARD.encode(
            p::message(&[
                double(1, 0.0),
                double(2, 0.0),
                p::bytes(4, &p::message(&[p::bytes(10, b"1050"), p::bytes(17, "听歌".as_bytes())]).unwrap()),
                p::uint(37, 0),
            ])
            .unwrap(),
        );
        let (ic2, title2, desc2, _) = decode_status_ext_info(&icon_only_ext);
        assert_eq!(ic2, "1050");
        assert_eq!(title2.as_deref(), Some("听歌"));
        assert_eq!(desc2, "");

        // Verify WeRun likeItem (CGI 1042) & GetUserRankDetailResponse (CGI 1043) & AddLike (CGI 1041)
        let friend_like = p::message(&[
            p::bytes(1, b"wxid_friend"),
            p::uint(2, 9876),
            p::uint(3, 2),
            p::uint(4, 5),
            p::uint(5, 1),
        ])
        .unwrap();
        let my_like = p::message(&[
            p::bytes(1, b"wxid_self"),
            p::uint(2, 12345),
            p::uint(3, 1),
            p::uint(4, 9),
        ])
        .unwrap();
        let like_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &friend_like),
            p::bytes(7, b"rank_20261215"),
            p::bytes(18, &my_like),
        ])
        .unwrap();
        let like_reply = decode_werun_rank_like_resp(&like_resp).unwrap();
        assert_eq!(like_reply.rank_id.as_deref(), Some("rank_20261215"));
        assert_eq!(like_reply.entries.len(), 2);
        assert_eq!(like_reply.entries[0].username, "wxid_self");
        assert_eq!(like_reply.entries[0].steps, 12345);
        assert_eq!(like_reply.entries[0].rank, 1);
        assert!(like_reply.entries[1].liked_by_me);
        let latest_req = p::decode(&encode_werun_rank_like_req(&state, None, true).unwrap()).unwrap();
        assert_eq!(opt_u32(&latest_req, 2).unwrap(), Some(1));
        assert_eq!(opt_str(&latest_req, 3).unwrap(), None);
        let hist_req = p::decode(&encode_werun_rank_like_req(&state, Some("rank_20261215"), true).unwrap()).unwrap();
        assert_eq!(opt_u32(&hist_req, 2).unwrap(), Some(0));
        assert_eq!(opt_str(&hist_req, 3).unwrap().as_deref(), Some("rank_20261215"));

        let like_req = encode_werun_like_req_with_base(&state, "wxid_friend", "rank_20261215", true, false).unwrap();
        assert_eq!(opt_u32(&p::decode(&like_req).unwrap(), 4).unwrap(), Some(1));

        let rank_desc = p::message(&[p::bytes(1, "今日步数".as_bytes()), p::uint(2, 6543)]).unwrap();
        let wr_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(4, &rank_desc),
            p::uint(19, 3),
            p::uint(22, 4),
        ])
        .unwrap();
        let ranks = decode_werun_rank_resp(&wr_resp, "wxid_self").unwrap();
        assert_eq!(ranks.len(), 1);
        assert_eq!(ranks[0].steps, 6543);
        assert_eq!(ranks[0].rank, 3);
        assert_eq!(ranks[0].like_count, 4);

        let btn = p::message(&[
            p::bytes(1, b"https://gongyi.qq.com/donate"),
            p::bytes(2, "捐赠步数".as_bytes()),
            p::bytes(3, b"https://example.com/icon.png"),
        ])
        .unwrap();
        let step_day = p::message(&[p::uint(1, 1734307200), p::uint(2, 24)]).unwrap();
        let sport_rec = p::message(&[
            p::bytes(2, "微信运动".as_bytes()),
            p::bytes(4, "步数".as_bytes()),
            p::uint(5, 24),
        ])
        .unwrap();
        let ecs_mini = p::message(&[
            p::bytes(1, b"wx1234567890abcdef"),
            p::bytes(2, b"gh_shop@app"),
            p::bytes(3, b"pages/index/index"),
            p::uint(4, 1035),
            p::uint(6, 0),
        ])
        .unwrap();
        let ecs_h5 = p::message(&[p::bytes(1, b"https://shop.example/h5")]).unwrap();
        let ecs_jump = p::message(&[p::bytes(2, &ecs_mini), p::bytes(4, &ecs_h5)]).unwrap();
        let mp_ecs = p::message(&[p::bytes(2, &ecs_jump)]).unwrap();
        let ecs_btn_raw = p::message(&[
            p::uint(1, 99),
            p::uint(2, 11),
            p::bytes(3, "官方小店".as_bytes()),
            p::uint(7, 11),
            p::bytes(10, &mp_ecs),
        ])
        .unwrap();
        let ecs_btn = decode_biz_menu_button(&ecs_btn_raw, 0).unwrap();
        assert_eq!(ecs_btn.ecs_mini_app_id.as_deref(), Some("wx1234567890abcdef"));
        assert_eq!(ecs_btn.ecs_mini_app_username.as_deref(), Some("gh_shop@app"));
        assert_eq!(ecs_btn.ecs_mini_app_path.as_deref(), Some("pages/index/index"));
        assert_eq!(ecs_btn.ecs_mini_app_scene, Some(1035));
        assert_eq!(ecs_btn.ecs_h5_url.as_deref(), Some("https://shop.example/h5"));

        let like_user = p::message(&[p::uint(1, 1734307260), p::bytes(2, b"wxid_liker")]).unwrap();
        let prof_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, b"https://example.com/cover.jpg"),
            p::bytes(3, "天天向上".as_bytes()),
            p::bytes(14, &step_day),
            p::uint(16, 1),
            p::bytes(17, &btn),
            p::uint(18, 1),
            p::uint(19, 1),
            p::bytes(21, &sport_rec),
            p::uint(22, 12),
            p::bytes(23, &like_user),
            p::uint(24, 1),
        ])
        .unwrap();
        let profile = decode_werun_user_profile_resp(&prof_resp, "wxid_friend").unwrap();
        assert_eq!(profile.username, "wxid_friend");
        assert_eq!(profile.cover_url.as_deref(), Some("https://example.com/cover.jpg"));
        assert_eq!(profile.motto.as_deref(), Some("天天向上"));
        assert_eq!(profile.today_steps, 24);
        assert_eq!(profile.rank, 1);
        assert_eq!(profile.like_count, 12);
        assert!(profile.is_liked);
        assert!(profile.is_liked_cover);
        assert!(profile.is_follower);
        assert_eq!(profile.donation_url.as_deref(), Some("https://gongyi.qq.com/donate"));
        assert_eq!(profile.buttons.len(), 1);
        assert_eq!(profile.recent_steps.len(), 1);
        assert_eq!(profile.like_list.len(), 1);
        assert_eq!(profile.like_list[0].username, "wxid_liker");

        let card_json = r#"{"card_list":[{"card_id":"c1","title":"10元代金券","brand_name":"Cafe"}]}"#;
        let home_elem = p::message(&[
            p::uint(1, 2),
            p::bytes(2, "会员卡".as_bytes()),
            p::bytes(4, "3张".as_bytes()),
        ])
        .unwrap();
        let home_list = p::message(&[p::bytes(1, &home_elem)]).unwrap();
        let cp_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, card_json.as_bytes()),
            p::bytes(4, &home_list),
        ])
        .unwrap();
        let cards = decode_card_pack_resp(&cp_resp).unwrap();
        assert_eq!(cards.len(), 2);
        assert_eq!(cards[0].title, "10元代金券");
        assert_eq!(cards[1].title, "会员卡");

        // Verify Ting CategoryFeedResponse (lines=2 -> MMListenCategoryFeedLine.items=2 -> MMListenItem + musicInfo=106)
        let music_info = p::message(&[
            p::bytes(1, b"Song A"),
            p::bytes(2, b"Singer B"),
            p::bytes(3, b"https://cdn.example/a.mp3"),
            p::uint(15, 210000),
        ])
        .unwrap();
        let listen_item = p::message(&[
            p::bytes(1, b"lid_1"),
            p::bytes(106, &music_info),
        ])
        .unwrap();
        let cat_line = p::message(&[p::bytes(2, &listen_item)]).unwrap();
        let cat_feed = p::message(&[p::bytes(2, &cat_line)]).unwrap();
        let tracks = decode_ting_tracks(&p::decode(&cat_feed).unwrap());
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].title, "Song A");
        assert_eq!(tracks[0].author, "Singer B");
        assert_eq!(tracks[0].audio_url.as_deref(), Some("https://cdn.example/a.mp3"));

        // Verify Ting DiscoverResponse distinguishes category cards vs playable tracks and does not leak web URL into audio_url
        let cover_info = p::message(&[p::bytes(2, b"https://cdn.example/cover_info.jpg")]).unwrap();
        let cat_item = p::message(&[
            p::bytes(1, b"cat_daily"),
            p::bytes(2, "每日音乐".as_bytes()),
            p::uint(14, 30),
            p::bytes(27, &cover_info),
            p::bytes(36, "每天更新的宝藏歌单".as_bytes()),
        ])
        .unwrap();
        let single_music = p::message(&[
            p::bytes(1, "晴天".as_bytes()),
            p::bytes(2, "周杰伦".as_bytes()),
            p::bytes(5, b"https://y.qq.com/song.html"),
            p::bytes(9, b"https://cdn.example/album.jpg"),
            p::uint(15, 269000),
        ])
        .unwrap();
        let single_item = p::message(&[
            p::bytes(1, b"lid_qingtian"),
            p::bytes(106, &single_music),
        ])
        .unwrap();
        let disc_cat_entry = p::message(&[
            p::bytes(1, b"disc_1"),
            p::bytes(3, "每日音乐".as_bytes()),
            p::bytes(103, &cat_item),
        ])
        .unwrap();
        let disc_track_entry = p::message(&[
            p::bytes(1, b"disc_2"),
            p::bytes(101, &single_item),
        ])
        .unwrap();
        let disc_line = p::message(&[
            p::bytes(1, b"line_rec"),
            p::bytes(3, "为你推荐".as_bytes()),
            p::bytes(4, &disc_cat_entry),
            p::bytes(4, &disc_track_entry),
        ])
        .unwrap();
        let disc_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(3, &disc_line),
            p::bytes(4, b"cursor_1"),
            p::uint(5, 1),
        ])
        .unwrap();
        let (sec, dtracks, dcats, dmore, dbuf) = decode_discover_response(&p::decode(&disc_resp).unwrap());
        assert_eq!(sec.len(), 1);
        assert_eq!(sec[0].title, "为你推荐");
        assert_eq!(sec[0].cards.len(), 1);
        assert_eq!(sec[0].cards[0].category_id.as_deref(), Some("cat_daily"));
        assert_eq!(sec[0].cards[0].cover_url.as_deref(), Some("https://cdn.example/cover_info.jpg"));
        assert_eq!(sec[0].cards[0].sub_title, "每天更新的宝藏歌单");
        assert_eq!(dtracks.len(), 1);
        assert_eq!(dtracks[0].audio_url, None);
        assert_eq!(dtracks[0].web_url.as_deref(), Some("https://y.qq.com/song.html"));
        assert_eq!(dcats.len(), 1);
        assert!(dmore);
        assert!(dbuf.is_some());

        // Verify MMListenUserPageResponse
        let user_sec = p::message(&[
            p::bytes(1, "我的音乐".as_bytes()),
            p::bytes(2, &cat_item),
        ])
        .unwrap();
        let user_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(3, &user_sec)]).unwrap();
        let (usec, ucats) = decode_user_page_response(&p::decode(&user_resp).unwrap());
        assert_eq!(usec.len(), 1);
        assert_eq!(usec[0].cards.len(), 1);
        assert_eq!(ucats[0].category_id, "cat_daily");

        // Verify MMListenFeedResponse
        let feed_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, b"feed_cursor"),
            p::bytes(3, &single_item),
            p::uint(5, 1),
        ])
        .unwrap();
        let (ftracks, fmore, fbuf) = decode_feed_response(&p::decode(&feed_resp).unwrap());
        assert_eq!(ftracks.len(), 1);
        assert_eq!(ftracks[0].listen_id, "lid_qingtian");
        assert!(fmore);
        assert!(fbuf.is_some());

        // Verify MMListenFeedResponse with tag 4 (cards -> items) & MMListenRelatedItem (tag 8) + Friend recommendInfo
        let card_msg = p::message(&[p::bytes(1, b"card_1"), p::bytes(3, &single_item)]).unwrap();
        let feed_card_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(4, &card_msg)]).unwrap();
        let (card_tracks, _, _) = decode_feed_response(&p::decode(&feed_card_resp).unwrap());
        assert_eq!(card_tracks.len(), 1);
        assert_eq!(card_tracks[0].listen_id, "lid_qingtian");

        let friend_user = p::message(&[p::bytes(3, "小明".as_bytes()), p::bytes(8, "单曲循环".as_bytes())]).unwrap();
        let friend_rec = p::message(&[p::bytes(3, &friend_user)]).unwrap();
        let rel_item = p::message(&[p::bytes(3, &single_item)]).unwrap();
        let idlist_rel_row = p::message(&[p::bytes(2, &friend_rec), p::bytes(8, &rel_item)]).unwrap();
        let idlist_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &idlist_rel_row)]).unwrap();
        let (rel_tracks, rel_pending) = {
            let dec = decode_idlist_response(&p::decode(&idlist_resp).unwrap());
            (dec.tracks, dec.pending)
        };
        assert!(rel_pending.is_empty());
        assert_eq!(rel_tracks.len(), 1);
        assert_eq!(rel_tracks[0].listen_id, "lid_qingtian");
        assert_eq!(rel_tracks[0].source_desc.as_deref(), Some("小明: 单曲循环"));
        assert_eq!(rel_tracks[0].friend_nickname.as_deref(), Some("小明"));

        // Verify jumpInfo.simplePlaylistInfo (tag 45 -> 6 -> 1) and recommendInfo.audioCategoryId (tag 19 -> 36)
        let jump_pl = p::message(&[p::bytes(1, b"cat_jump_friend")]).unwrap();
        let jump_info = p::message(&[p::bytes(6, &jump_pl)]).unwrap();
        let jump_cat = p::message(&[p::bytes(2, "朋友分享".as_bytes()), p::bytes(45, &jump_info)]).unwrap();
        let parsed_jump = decode_mm_listen_category_item(&p::decode(&jump_cat).unwrap()).unwrap();
        assert_eq!(parsed_jump.category_id, "cat_jump_friend");

        let audio_rec = p::message(&[p::bytes(36, b"cat_audio_rec")]).unwrap();
        let audio_cat = p::message(&[p::bytes(2, "每日音频".as_bytes()), p::bytes(19, &audio_rec)]).unwrap();
        let parsed_audio = decode_mm_listen_category_item(&p::decode(&audio_cat).unwrap()).unwrap();
        assert_eq!(parsed_audio.category_id, "cat_audio_rec");

        // Verify MMListenPlayResponse (skip encrypted playUrls, fallback to unencrypted or ttsPlayUrls)
        let enc_url = p::message(&[
            p::bytes(1, b"https://cdn.example/enc.m4a"),
            p::bytes(3, b"secret_key"),
        ])
        .unwrap();
        let plain_url = p::message(&[
            p::bytes(1, b"https://cdn.example/plain.m4a"),
        ])
        .unwrap();
        let play_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(6, &enc_url),
            p::bytes(6, &plain_url),
            p::uint(4, 1),
            p::bytes(13, "试听30秒".as_bytes()),
        ])
        .unwrap();
        let pinfo = decode_play_response(&p::decode(&play_resp).unwrap(), "lid_qingtian");
        assert_eq!(pinfo.play_url.as_deref(), Some("https://cdn.example/plain.m4a"));
        assert!(pinfo.is_try);
        assert_eq!(pinfo.try_wording.as_deref(), Some("试听30秒"));

        // Verify MMListenSearchResponse
        let s_music_item = p::message(&[
            p::bytes(1, "晴天".as_bytes()),
            p::bytes(2, "周杰伦".as_bytes()),
            p::bytes(5, &single_item),
        ])
        .unwrap();
        let s_music_bucket = p::message(&[p::bytes(2, &s_music_item)]).unwrap();
        let s_pl_item = p::message(&[p::bytes(6, &cat_item)]).unwrap();
        let s_pl_bucket = p::message(&[p::bytes(2, &s_pl_item)]).unwrap();
        let s_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &s_music_bucket),
            p::bytes(7, &s_pl_bucket),
        ])
        .unwrap();
        let (ssec, stracks, scats, _, _) = decode_search_response(&p::decode(&s_resp).unwrap());
        assert_eq!(ssec.len(), 2);
        assert_eq!(stracks.len(), 1);
        assert_eq!(scats.len(), 1);

        let qr = inspect_migration_qr("weixin://dl/chatmigrate?ip=192.168.1.5&port=9900&ticket=abc123");
        assert!(qr.is_valid_migration_qr);
        assert_eq!(qr.host_hint.as_deref(), Some("192.168.1.5"));
        assert_eq!(qr.port_hint, Some(9900));
        assert_eq!(qr.session_id.as_deref(), Some("abc123"));

        // Wire-type mismatch tolerance: varint on tag 5 must never throw "Invalid bytes field 5".
        let raw_varint5 = p::message(&[p::uint(5, 2)]).unwrap();
        let fields_varint5 = p::decode(&raw_varint5).unwrap();
        assert_eq!(opt_str(&fields_varint5, 5).unwrap(), None);
        assert_eq!(opt_bytes(&fields_varint5, 5).unwrap(), None);

        // BizProfileV2Resp with varint tags 2, 4, 5 in BizAccountInfo and unexpected varint on tag 5
        // in BizBaseInfo & BizMessageList must decode cleanly without error.
        let biz_acct = p::message(&[
            p::bytes(1, b"gh_507a8d481b04"),
            p::uint(2, 0),
            p::uint(4, 1),
            p::uint(5, 1),
        ])
        .unwrap();
        let biz_base = p::message(&[
            p::uint(1, 0),
            p::uint(2, 7),
            p::uint(3, 1),
            p::uint(5, 99),
            p::bytes(8, "兴业银行".as_bytes()),
        ])
        .unwrap();
        let detail = p::message(&[
            p::bytes(1, "兴业借记卡".as_bytes()),
            p::bytes(5, b"https://mp.weixin.qq.com/s/test"),
        ])
        .unwrap();
        let app_msg = p::message(&[p::bytes(2, &detail)]).unwrap();
        let msg = p::message(&[p::bytes(6, &app_msg)]).unwrap();
        let msg_list = p::message(&[p::bytes(1, &msg), p::uint(5, 1)]).unwrap();
        let biz_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &biz_acct),
            p::bytes(3, &biz_base),
            p::bytes(4, &msg_list),
        ])
        .unwrap();
        let decoded = decode_biz_profile_v2_resp(&biz_resp, "gh_507a8d481b04").unwrap();
        assert_eq!(decoded.service_type, 1);
        assert_eq!(decoded.nickname.as_deref(), Some("兴业银行"));
        assert_eq!(decoded.articles.len(), 1);
        assert_eq!(decoded.articles[0].title, "兴业借记卡");

        // Verify BizProfileV2Req actionType: 0 for first page, 1 for pagination
        let first_req = p::decode(&encode_biz_profile_v2_req(&state, "gh_test", &[], 10).unwrap()).unwrap();
        assert_eq!(opt_u32(&first_req, 3).unwrap(), Some(0));
        let next_req = p::decode(&encode_biz_profile_v2_req(&state, "gh_test", b"cursor", 10).unwrap()).unwrap();
        assert_eq!(opt_u32(&next_req, 3).unwrap(), Some(1));

        // Verify WebSearchRequest puts displayPattern=2 on tag 15 and extract_search_json captures gh_ items
        let ws_req = p::decode(&encode_web_search_request("兴业", 1, 22, "s1", "sess1").unwrap()).unwrap();
        assert_eq!(opt_u32(&ws_req, 15).unwrap(), Some(2));
        let json_val = serde_json::json!({
            "data": [{
                "title": "<em class=\"highlight\">兴业银行</em>",
                "userName": "gh_507a8d481b04",
                "signature": "系统重要性银行"
            }]
        });
        let mut ws_items = Vec::new();
        let mut ws_sugs = Vec::new();
        let mut ws_rel = Vec::new();
        extract_search_json_full(&json_val, "officialAccounts", &mut ws_items, &mut ws_sugs, &mut ws_rel);
        assert_eq!(ws_items.len(), 1);
        assert_eq!(ws_items[0].title, "兴业银行");
        assert_eq!(ws_items[0].biz_username.as_deref(), Some("gh_507a8d481b04"));
    }

    #[test]
    fn ting_search_encoding_and_decoding_verified() {
        let fields = encode_ting_search_fields("许嵩", 1, None, 1797340670000).unwrap();
        let req_raw = p::message(&fields).unwrap();
        let req = p::decode(&req_raw).unwrap();
        assert_eq!(opt_u32(&req, 2).unwrap(), Some(1));
        assert_eq!(opt_str(&req, 3).unwrap().as_deref(), Some("许嵩"));
        assert_eq!(opt_u32(&req, 4).unwrap(), Some(0));
        assert_eq!(opt_u32(&req, 5).unwrap(), Some(15));
        assert_eq!(opt_u32(&req, 6).unwrap(), Some(1));
        assert!(!opt_str(&req, 9).unwrap().unwrap_or_default().is_empty());
        assert!(!opt_str(&req, 100).unwrap().unwrap_or_default().is_empty());
        let music_base_raw = opt_bytes(&req, 1001).unwrap().unwrap();
        let music_base = p::decode(&music_base_raw).unwrap();
        let opts_raw = opt_bytes(&music_base, 3).unwrap().unwrap();
        let opts = p::decode(&opts_raw).unwrap();
        assert_eq!(opt_u32(&opts, 14).unwrap(), Some(1));

        // Verify fallback from 0 -> 1
        let fields_zero = encode_ting_search_fields("许嵩", 0, None, 123).unwrap();
        let req_zero = p::decode(&p::message(&fields_zero).unwrap()).unwrap();
        assert_eq!(opt_u32(&req_zero, 2).unwrap(), Some(1));

        // Verify decode_search_response decodes lines (tag 8) + mpUser (tag 6)
        let cat_item = p::message(&[
            p::bytes(1, b"cat_mp_1"),
            p::bytes(2, "许嵩官方公众号".as_bytes()),
        ])
        .unwrap();
        let res_item = p::message(&[
            p::bytes(1, "许嵩官方公众号".as_bytes()),
            p::bytes(6, &cat_item),
        ])
        .unwrap();
        let mp_bucket = p::message(&[p::bytes(2, &res_item)]).unwrap();
        let line = p::message(&[
            p::uint(1, 6),
            p::bytes(6, &mp_bucket),
            p::bytes(102, "相关公众号".as_bytes()),
        ])
        .unwrap();
        let resp = p::message(&[p::bytes(8, &line), p::uint(100, 1)]).unwrap();
        let resp_fields = p::decode(&resp).unwrap();
        let (sections, _tracks, categories, has_more, _buf) = decode_search_response(&resp_fields);
        assert!(has_more);
        assert_eq!(categories.len(), 1);
        assert_eq!(categories[0].name, "许嵩官方公众号");
        assert_eq!(sections.len(), 1);
        assert_eq!(sections[0].title, "相关公众号");
    }

    #[test]
    fn pardus_and_web_search_protocols_verified() {
        let base_ok = p::message(&[p::uint(1, 0), p::bytes(2, b"")]).unwrap();

        // 1. PardusSearchRequest fields
        let pardus_req = encode_pardus_search_request("微信", 0, 3, "sess_1", "req_1").unwrap();
        let pf = p::decode(&pardus_req).unwrap();
        assert_eq!(opt_str(&pf, 1).unwrap().as_deref(), Some("微信"));
        assert_eq!(opt_str(&pf, 3).unwrap().as_deref(), Some("sess_1"));
        assert_eq!(opt_str(&pf, 4).unwrap().as_deref(), Some("req_1"));
        assert_eq!(opt_u32(&pf, 6).unwrap(), Some(1));
        assert_eq!(opt_u32(&pf, 7).unwrap(), Some(WEB_SEARCH_CLI_VERSION));
        assert_eq!(opt_u32(&pf, 9).unwrap(), Some(3));
        assert_eq!(opt_u32(&pf, 13).unwrap(), Some(1));
        assert!(opt_bytes(&pf, 11).unwrap().is_some());
        assert_eq!(repeated_bytes(&pf, 15).len(), 3);

        // 2. PardusSearchResponse decoding (SugResult, relatedResult, BizResult, WeappResult, DocResult, PardusResult)
        let sug_item = p::message(&[p::bytes(1, "微信小程序".as_bytes())]).unwrap();
        let sug_res = p::message(&[p::bytes(1, &sug_item)]).unwrap();
        let rel_item = p::message(&[p::bytes(1, "微信官方".as_bytes())]).unwrap();
        let rel_res = p::message(&[p::bytes(1, &rel_item)]).unwrap();
        let biz_cc = p::message(&[
            p::bytes(1, b"gh_12345678"),
            p::bytes(2, "微信派".as_bytes()),
            p::bytes(3, "官方公众号".as_bytes()),
            p::bytes(4, b"https://example.com/icon.png"),
            p::bytes(5, "微信官方".as_bytes()),
        ])
        .unwrap();
        let biz_res = p::message(&[p::bytes(1, &biz_cc)]).unwrap();
        let weapp_cc = p::message(&[
            p::bytes(1, b"wa_1"),
            p::bytes(2, "微信小商店".as_bytes()),
            p::bytes(3, "官方购物小程序".as_bytes()),
        ])
        .unwrap();
        let weapp_res = p::message(&[p::bytes(1, &weapp_cc), p::bytes(2, b"gh_weapp@app")]).unwrap();
        let doc_cc = p::message(&[p::bytes(1, b"doc_1"), p::bytes(2, "微信8.0.81更新".as_bytes())]).unwrap();
        let doc_res = p::message(&[
            p::bytes(1, &doc_cc),
            p::bytes(2, b"https://mp.weixin.qq.com/s/abc"),
            p::bytes(3, b"2026-12-15"),
        ])
        .unwrap();
        let br = p::message(&[
            p::uint(1, 1),
            p::bytes(2, &biz_res),
            p::bytes(3, &weapp_res),
            p::bytes(4, &doc_res),
        ])
        .unwrap();
        let resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, b"search_id_1"),
            p::bytes(3, &sug_res),
            p::bytes(4, &br),
            p::bytes(8, &rel_res),
        ])
        .unwrap();
        let decoded = decode_pardus_search_resp(&resp, "all").unwrap();
        assert_eq!(decoded.suggestions, vec!["微信小程序"]);
        assert_eq!(decoded.related_queries, vec!["微信官方"]);
        assert_eq!(decoded.items.len(), 3);
        assert_eq!(decoded.items[0].biz_username.as_deref(), Some("gh_12345678"));
        assert_eq!(decoded.items[1].weapp_username.as_deref(), Some("gh_weapp@app"));
        assert_eq!(decoded.items[2].url, "https://mp.weixin.qq.com/s/abc");

        // 3. WebSearchRequest with offset & SearchGuideRequest
        let ws = encode_web_search_request_with_offset("Rust", 2, 20, 10, "sid", "sess").unwrap();
        let wf = p::decode(&ws).unwrap();
        assert_eq!(opt_u32(&wf, 3).unwrap(), Some(10));
        assert_eq!(opt_u32(&wf, 8).unwrap(), Some(20));
        assert!(opt_bytes(&wf, 27).unwrap().is_some());
        assert_eq!(repeated_bytes(&wf, 17).len(), 3);

        let gf = p::decode(&encode_search_guide_request(0, 20).unwrap()).unwrap();
        assert_eq!(opt_u32(&gf, 1).unwrap(), Some(20));
        assert!(opt_bytes(&gf, 9).unwrap().is_some());
        assert!(!opt_str(&gf, 7).unwrap().unwrap_or_default().is_empty());

        // 4. FinderSearch pagination decoding (offset=3, continueFlag=4, lastBuff=6, objectContinueFlag=9)
        let f_page = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(3, 15),
            p::uint(4, 1),
            p::bytes(6, b"finder_search_buf_1"),
            p::uint(9, 0),
        ])
        .unwrap();
        let (next_off, more, buf) = decode_finder_search_pagination(&p::decode(&f_page).unwrap(), 0).unwrap();
        assert_eq!(next_off, 15);
        assert!(more);
        assert_eq!(buf, Some(STANDARD.encode(b"finder_search_buf_1")));

        let f_end = p::message(&[
            p::bytes(1, &base_ok),
            p::uint(3, 15),
            p::uint(4, 0),
            p::uint(9, 0),
        ])
        .unwrap();
        let (_, more_end, buf_end) = decode_finder_search_pagination(&p::decode(&f_end).unwrap(), 15).unwrap();
        assert!(!more_end);
        assert_eq!(buf_end, None);

        // 5. Verified WeChat 8.0.81 Search vertical businessTypes + WebSearchConfig + SearchWebQuery + rich JSON decoding
        assert_eq!(search_business_type_for_category("all"), 0);
        assert_eq!(search_business_type_for_category("officialAccounts"), 1);
        assert_eq!(search_business_type_for_category("articles"), 2);
        assert_eq!(search_business_type_for_category("moments"), 8);
        assert_eq!(search_business_type_for_category("serviceAccounts"), 52);
        assert_eq!(search_business_type_for_category("weapp"), 64);
        assert_eq!(search_business_type_for_category("sticker"), 384);
        assert_eq!(search_business_type_for_category("music"), 512);
        assert_eq!(search_business_type_for_category("audio"), 512);
        assert_eq!(search_business_type_for_category("channels"), 4_194_304);
        assert_eq!(search_business_type_for_category("service"), 20_971_520);
        assert_eq!(search_business_type_for_category("wiki"), 262_144);
        assert_eq!(search_business_type_for_category("wxindex"), 8192);
        assert_eq!(WEB_SEARCH_CONFIG_CGI, 1948);
        assert_eq!(SEARCH_WEB_QUERY_CGI, 2975);

        let cfg = p::decode(&encode_web_search_config_request(20, 0).unwrap()).unwrap();
        assert_eq!(opt_u32(&cfg, 1).unwrap(), Some(WEB_SEARCH_CLI_VERSION));
        assert_eq!(opt_str(&cfg, 2).unwrap().as_deref(), Some("zh_CN"));
        assert_eq!(repeated_bytes(&cfg, 6).len(), 3);
        assert_eq!(opt_u32(&cfg, 7).unwrap(), Some(20));

        let swq = p::decode(&encode_search_web_query_request("{\"query\":\"test\"}", "req_swq_1").unwrap()).unwrap();
        assert_eq!(opt_str(&swq, 2).unwrap().as_deref(), Some("req_swq_1"));
        assert_eq!(repeated_bytes(&swq, 3).len(), 2);

        let rich_json = serde_json::json!({
            "data": [
                {
                    "title": "<em class=\"highlight\">小程序</em>助手",
                    "appId": "wx1234567890abcdef",
                    "weappUserName": "gh_weapphelper@app",
                    "pagePath": "pages/index/index",
                    "desc": "官方小程序开发工具"
                },
                {
                    "title": "经典黑胶",
                    "listenId": "listen_001",
                    "audioUrl": "https://music.example.com/1.mp3",
                    "durationMs": 215000,
                    "author": "示例歌手"
                },
                {
                    "title": "精选咖啡豆",
                    "price": "59.9",
                    "url": "https://shop.example.com/item/1",
                    "shopName": "微信小店"
                },
                {
                    "hotwordName": "今日热搜词"
                }
            ]
        });
        let mut r_items = Vec::new();
        let mut r_sugs = Vec::new();
        let mut r_rel = Vec::new();
        extract_search_json_full(&rich_json, "guide", &mut r_items, &mut r_sugs, &mut r_rel);
        assert!(r_sugs.contains(&"今日热搜词".to_owned()));
        assert!(r_items.iter().any(|i| i.weapp_app_id.as_deref() == Some("wx1234567890abcdef") && i.weapp_path.as_deref() == Some("pages/index/index")));
        assert!(r_items.iter().any(|i| i.listen_id.as_deref() == Some("listen_001") && i.duration_ms == Some(215000)));
        assert!(r_items.iter().any(|i| i.price_text.as_deref() == Some("¥59.9")));

        // Verify FinderObject search highlight HTML & entities are cleaned properly
        let obj_desc = p::message(&[
            p::bytes(1, "<em class=\"highlight\">特朗普</em>念多国领导人名字，&quot;A &amp; B&quot; (3 < 5)".as_bytes()),
        ])
        .unwrap();
        let finder_obj = p::message(&[
            p::uint(1, 987654321),
            p::bytes(2, "<em class=\"highlight\">环球每日热搜</em>".as_bytes()),
            p::bytes(3, b"v2_finder_user"),
            p::bytes(4, &obj_desc),
        ])
        .unwrap();
        let decoded = decode_finder_object(&finder_obj).unwrap();
        assert_eq!(decoded.nickname, "环球每日热搜");
        assert_eq!(decoded.description, "特朗普念多国领导人名字，\"A & B\" (3 < 5)");

        // DelContact Oplog CmdId must be 4 (verified in WeChat 8.0.81 CContactOPLog::add_DeleteContact).
        assert_eq!(DEL_CONTACT_CMD_ID, 4);

        // apply_biz_contact_enrichment must read bitMask/bitVal for the subscription state.
        for (bit_val, expected) in [(1u64, true), (0u64, false)] {
            let mod_biz = p::message(&[
                p::bytes(2, &sk_string("招商银行").unwrap()),
                p::uint(7, 1),
                p::uint(8, bit_val),
            ])
            .unwrap();
            let get_contact = p::message(&[p::bytes(1, &base_ok), p::bytes(3, &mod_biz)]).unwrap();
            let mut reply = BizProfileReply {
                username: "gh_cmb".into(),
                nickname: None,
                brand_icon_url: None,
                service_type: 1,
                original_article_count: 0,
                friend_subscribe_count: 0,
                original_content_str: None,
                friend_subscribe_str: None,
                signature: None,
                verify_info: None,
                is_verified: false,
                region: None,
                is_subscribed: !expected,
                articles: Vec::new(),
                menu_buttons: Vec::new(),
                next_offset_base64: None,
                has_more: false,
            };
            apply_biz_contact_enrichment(&get_contact, &mut reply).unwrap();
            assert_eq!(reply.is_subscribed, expected);
        }

        // SearchContact decoding carries avatar and marks gh_* accounts as biz.
        let sc = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &sk_string("gh_cmb").unwrap()),
            p::bytes(3, &sk_string("招商银行").unwrap()),
            p::bytes(10, "信用卡服务".as_bytes()),
            p::bytes(28, b"https://wx.qlogo.cn/mmhead/cmb/132"),
        ])
        .unwrap();
        let found = decode_search_contact_resp(&sc).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].biz_username.as_deref(), Some("gh_cmb"));
        assert_eq!(found[0].icon_url.as_deref(), Some("https://wx.qlogo.cn/mmhead/cmb/132"));

        // TextStatus full extInfo decoding (expireTime + topicTitle + plain text fallback).
        let topic_bytes = p::message(&[
            p::bytes(1, b"1010"),
            p::bytes(10, b"1010"),
            p::bytes(17, "美滋滋".as_bytes()),
        ])
        .unwrap();
        let status_ext = p::message(&[
            p::bytes(4, &topic_bytes),
            p::bytes(10, "早安世界".as_bytes()),
            p::uint(11, 1_700_000_000),
            p::uint(12, 1_700_086_400),
        ])
        .unwrap();
        let status_b64 = STANDARD.encode(&status_ext);
        let decoded_ts =
            decode_status_ext_info_full(Some("st_1"), Some("备用文本"), Some(&status_b64)).unwrap();
        assert_eq!(decoded_ts.status_id, "st_1");
        assert_eq!(decoded_ts.icon_id, "1010");
        assert_eq!(decoded_ts.topic_title.as_deref(), Some("美滋滋"));
        assert_eq!(decoded_ts.description, "早安世界");
        assert_eq!(decoded_ts.create_time, 1_700_000_000);
        assert_eq!(decoded_ts.expire_time, 1_700_086_400);

        let fallback_ts = decode_status_ext_info_full(Some("st_2"), Some("喝咖啡"), None).unwrap();
        assert_eq!(fallback_ts.status_id, "st_2");
        assert_eq!(fallback_ts.description, "喝咖啡");
        assert!(decode_status_ext_info_full(None, None, None).is_none());

        // decode_idlist_response preserves sourceDesc for hydrated tracks and queues bare IDs for listenitem hydration.
        let full_listen_item = p::message(&[
            p::bytes(1, b"lid_full"),
            p::bytes(13, "晴天".as_bytes()),
            p::bytes(14, "周杰伦".as_bytes()),
        ])
        .unwrap();
        let res_with_item = p::message(&[
            p::bytes(1, b"lid_full"),
            p::bytes(6, &full_listen_item),
            p::bytes(19, "朋友A分享".as_bytes()),
        ])
        .unwrap();
        let res_bare = p::message(&[
            p::bytes(1, b"lid_bare"),
            p::bytes(19, "朋友B分享".as_bytes()),
        ])
        .unwrap();
        let simple_pb = p::message(&[
            p::bytes(1, b"lid_simple"),
            p::uint(2, 1),
            p::bytes(3, "稻香".as_bytes()),
            p::bytes(4, "周杰伦".as_bytes()),
            p::uint(6, 223_000),
        ])
        .unwrap();
        let res_simple = p::message(&[
            p::bytes(1, b"lid_simple"),
            p::bytes(9, &simple_pb),
            p::bytes(19, "朋友C分享".as_bytes()),
        ])
        .unwrap();
        let echo_music = p::message(&[
            p::bytes(1, b"lid_echo"),
            p::bytes(13, "夜曲".as_bytes()),
            p::bytes(14, "周杰伦".as_bytes()),
        ])
        .unwrap();
        let echo_item = p::message(&[
            p::bytes(3, "晚安好梦".as_bytes()),
            p::bytes(5, &echo_music),
        ])
        .unwrap();
        let res_echo = p::message(&[
            p::bytes(1, b"lid_echo"),
            p::bytes(20, &echo_item),
        ])
        .unwrap();
        let idlist_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &res_with_item),
            p::bytes(2, &res_bare),
            p::bytes(2, &res_simple),
            p::bytes(2, &res_echo),
            p::uint(4, 1),
        ])
        .unwrap();
        let decoded_idlist = p::decode(&idlist_resp).unwrap();
        let dec = decode_idlist_response(&decoded_idlist);
        assert!(dec.has_more);
        assert_eq!(dec.tracks.len(), 2);
        assert_eq!(dec.tracks[0].listen_id, "lid_full");
        assert_eq!(dec.tracks[0].source_desc.as_deref(), Some("朋友A分享"));
        assert_eq!(dec.tracks[1].listen_id, "lid_echo");
        assert_eq!(dec.tracks[1].source_desc.as_deref(), Some("晚安好梦"));
        assert_eq!(dec.pending.len(), 2);
        assert_eq!(dec.pending[0].listen_id, "lid_bare");
        assert_eq!(dec.pending[0].meta.source_desc.as_deref(), Some("朋友B分享"));
        assert!(dec.pending[0].simple_fallback.is_none());
        assert_eq!(dec.pending[1].listen_id, "lid_simple");
        assert_eq!(dec.pending[1].meta.source_desc.as_deref(), Some("朋友C分享"));
        assert_eq!(dec.pending[1].simple_fallback.as_ref().map(|t| t.title.as_str()), Some("稻香"));

        // Verify MMListenMusicBaseRequest carries musicGlobalContextBuffer (tag 1) & capability options (tag 3),
        // decode_idlist_response decodes replaceRecommendInfo.jumpCategoryId (tag 11 -> 6), toastMessage (tag 16),
        // friend avatars, and decode_category_feed_response extracts jumpInfo playable + topListenIds.
        let mb_raw = ting_music_base_request_with_ctx(Some(b"ctx_buf")).unwrap();
        let mbf = p::decode(&mb_raw).unwrap();
        assert_eq!(opt_bytes(&mbf, 1).unwrap(), Some(b"ctx_buf".as_slice()));
        assert!(p::optional_data(&mbf, 3).unwrap().is_some());

        let rep_rec = p::message(&[p::bytes(6, b"cat_replace_jump")]).unwrap();
        let fuser = p::message(&[
            p::bytes(3, "小红".as_bytes()),
            p::bytes(4, b"https://wx.qlogo.cn/friend_a.jpg"),
            p::bytes(8, "好听".as_bytes()),
        ])
        .unwrap();
        let frec = p::message(&[p::bytes(3, &fuser)]).unwrap();
        let idl_row = p::message(&[
            p::bytes(4, b"lid_base_4"),
            p::bytes(2, &frec),
        ])
        .unwrap();
        let idl_jump = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &idl_row),
            p::bytes(11, &rep_rec),
            p::bytes(16, "暂无更多推荐".as_bytes()),
        ])
        .unwrap();
        let dec_jump = decode_idlist_response(&p::decode(&idl_jump).unwrap());
        assert_eq!(dec_jump.replace_jump_cid.as_deref(), Some("cat_replace_jump"));
        assert_eq!(dec_jump.toast_message.as_deref(), Some("暂无更多推荐"));
        assert_eq!(dec_jump.pending.len(), 1);
        assert_eq!(dec_jump.pending[0].listen_id, "lid_base_4");
        assert_eq!(dec_jump.pending[0].meta.friend_nickname.as_deref(), Some("小红"));
        assert_eq!(dec_jump.pending[0].meta.friend_avatar_url.as_deref(), Some("https://wx.qlogo.cn/friend_a.jpg"));

        let cf_jump_sp = p::message(&[
            p::bytes(1, b"lid_jump_sp"),
            p::bytes(3, "漂洋过海".as_bytes()),
            p::bytes(4, "娃娃".as_bytes()),
        ])
        .unwrap();
        let cf_jump = p::message(&[p::bytes(9, &cf_jump_sp)]).unwrap();
        let cf_item = p::message(&[
            p::bytes(6, &frec),
            p::bytes(12, b"lid_top_pending"),
            p::bytes(13, &cf_jump),
        ])
        .unwrap();
        let cf_line = p::message(&[p::bytes(1, "朋友分享".as_bytes()), p::bytes(2, &cf_item)]).unwrap();
        let cf_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &cf_line)]).unwrap();
        let (cf_tracks, cf_pending, _, _, _) =
            decode_category_feed_response(&p::decode(&cf_resp).unwrap(), "cat_x");
        assert_eq!(cf_tracks.len(), 1);
        assert_eq!(cf_tracks[0].listen_id, "lid_jump_sp");
        assert_eq!(cf_tracks[0].friend_nickname.as_deref(), Some("小红"));
        assert_eq!(cf_pending, vec!["lid_top_pending"]);

        // decode_listen_item_response_items unwraps MMListenItemResponse_Result (tag 2 = item) + backfills listenId from tag 1.
        let inner_no_id = p::message(&[p::bytes(13, "七里香".as_bytes())]).unwrap();
        let wrapped_res = p::message(&[
            p::bytes(1, b"lid_wrapped"),
            p::bytes(2, &inner_no_id),
        ])
        .unwrap();
        let item_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &wrapped_res),
        ])
        .unwrap();
        let decoded_item_resp = p::decode(&item_resp).unwrap();
        let hydrated = decode_listen_item_response_items(&decoded_item_resp);
        assert_eq!(hydrated.len(), 1);
        assert_eq!(hydrated[0].listen_id, "lid_wrapped");
        assert_eq!(hydrated[0].title, "七里香");

        // decode_mixed_list_response extracts tag 3 (listenItem), tag 4 (categoryComposedItem), and tag 1 (pending listenId).
        let mix_direct = p::message(&[
            p::bytes(3, &p::message(&[p::bytes(1, b"mix_1"), p::bytes(13, "Track1".as_bytes())]).unwrap()),
        ])
        .unwrap();
        let mix_composed = p::message(&[
            p::bytes(4, &p::message(&[
                p::bytes(2, &p::message(&[p::bytes(1, b"mix_2"), p::bytes(13, "Track2".as_bytes())]).unwrap()),
            ]).unwrap()),
        ])
        .unwrap();
        let mix_pending = p::message(&[p::bytes(1, b"mix_pending")]).unwrap();
        let mixed_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &mix_direct),
            p::bytes(2, &mix_composed),
            p::bytes(2, &mix_pending),
            p::uint(4, 1),
        ])
        .unwrap();
        let decoded_mixed = p::decode(&mixed_resp).unwrap();
        let (mtracks, mpending, mhas_more, _) = decode_mixed_list_response(&decoded_mixed);
        assert!(mhas_more);
        assert_eq!(mtracks.len(), 2);
        assert_eq!(mtracks[0].listen_id, "mix_1");
        assert_eq!(mtracks[1].listen_id, "mix_2");
        assert_eq!(mpending, vec!["mix_pending"]);

        // FinderUserPagePreviewResponse: contact(2) + forbiddenFlag(3) + object(4)
        assert_eq!(FINDER_USER_PAGE_PREVIEW_CGI, 6611);
        let fc = p::message(&[
            p::bytes(1, b"v2_creator@finder"),
            p::bytes(2, "视频号博主".as_bytes()),
            p::bytes(3, b"https://cdn.example/head.jpg"),
            p::bytes(5, "个人简介".as_bytes()),
            p::uint(6, 1),
            p::uint(24, 321),
            p::uint(27, 12),
        ])
        .unwrap();
        let preview_ok = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &fc),
            p::uint(3, 0),
            p::bytes(4, &finder_obj),
        ])
        .unwrap();
        let decoded_preview = decode_finder_contact_preview_resp(&p::decode(&preview_ok).unwrap()).unwrap();
        let creator = decoded_preview.creator.unwrap();
        assert_eq!(creator.username, "v2_creator@finder");
        assert_eq!(creator.nickname, "视频号博主");
        assert_eq!(creator.fans_count, 321);
        assert_eq!(creator.feed_count, 12);
        assert_eq!(decoded_preview.feeds.len(), 1);

        let preview_forbidden = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &fc),
            p::uint(3, 1),
            p::bytes(4, &finder_obj),
        ])
        .unwrap();
        let hidden = decode_finder_contact_preview_resp(&p::decode(&preview_forbidden).unwrap()).unwrap();
        let hidden_creator = hidden.creator.expect("forbiddenFlag=1 still keeps FinderContact");
        assert_eq!(hidden_creator.username, "v2_creator@finder");
        assert!(hidden.feeds.is_empty());

        // Verify FinderUserPagePreviewRequest encoding uses FinderBaseRequest.scene=79 and scene=1 without contactType=3.
        let st = crate::pb_helpers::test_account_state();
        let preview_req_raw = encode_finder_contact_preview_req(&st, true, "wxid_friend", "", 1).unwrap();
        let prf = p::decode(&preview_req_raw).unwrap();
        let fbase = p::decode(opt_bytes(&prf, 2).unwrap().unwrap()).unwrap();
        assert_eq!(opt_u32(&fbase, 2).unwrap(), Some(79));
        assert_eq!(opt_str(&prf, 3).unwrap().as_deref(), Some("wxid_friend"));
        assert_eq!(opt_u32(&prf, 4).unwrap(), None);
        assert_eq!(opt_u32(&prf, 6).unwrap(), Some(1));

        // SnsSearchObjectRequest / Response (CGI 9825)
        let sns_req = encode_sns_search_object_request(&base_req_for(&st, true).unwrap(), "咖啡", "", "").unwrap();
        let srf = p::decode(&sns_req).unwrap();
        assert_eq!(opt_str(&srf, 2).unwrap().as_deref(), Some("咖啡"));
        let xml = b"<TimelineObject><contentDesc>Weekend coffee</contentDesc><ContentObject><title>Cafe</title><contentUrl>https://example.com/c</contentUrl></ContentObject></TimelineObject>";
        let env = p::message(&[p::uint(1, xml.len() as u64), p::bytes(2, xml)]).unwrap();
        let sns_obj = p::message(&[
            p::uint(1, 1234567890123),
            p::bytes(2, b"wxid_alice"),
            p::bytes(3, "Alice".as_bytes()),
            p::uint(4, 1700000000),
            p::bytes(5, &env),
        ])
        .unwrap();
        let sns_item = p::message(&[p::bytes(1, &sns_obj)]).unwrap();
        let sns_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &sns_item)]).unwrap();
        let dec_sns = decode_sns_search_object_response(&sns_resp).unwrap();
        assert_eq!(dec_sns.items.len(), 1);
        assert_eq!(dec_sns.items[0].sns_feed_id.as_deref(), Some("1234567890123"));
        assert_eq!(dec_sns.items[0].sns_publisher.as_deref(), Some("wxid_alice"));
        assert_eq!(dec_sns.items[0].title, "Weekend coffee");

        // WxIndex JSON extraction (legacy + native 148-wxindex container + non-index filtering)
        let idx_val = serde_json::json!({
            "data": [{
                "title": "AI",
                "indexValue": 12504321,
                "dayRate": "+14.2%",
                "trend": [100, 120, 150, 180],
                "summary": "微信指数日环比上升"
            }]
        });
        let mut idx_items = Vec::new();
        let mut idx_sugs = Vec::new();
        let mut idx_rel = Vec::new();
        extract_search_json_full(&idx_val, "wxindex", &mut idx_items, &mut idx_sugs, &mut idx_rel);
        assert_eq!(idx_items.len(), 1);
        assert_eq!(idx_items[0].item_type.as_deref(), Some("wxindex"));
        assert_eq!(idx_items[0].index_value, Some(12504321));
        assert_eq!(idx_items[0].index_day_rate.as_deref(), Some("+14.2%"));
        assert_eq!(idx_items[0].index_rate_sign, Some(1));
        assert_eq!(idx_items[0].index_series, vec![100, 120, 150, 180]);

        let native_wxindex_val = serde_json::json!({
            "data": [
                {
                    "type": 1058,
                    "source": {
                        "title": "眼泪 - 微信指数",
                        "data": [
                            { "timestamp": 1765814400u64, "index": 13123674u64 },
                            { "timestamp": 1765900800u64, "index": 12185331u64 }
                        ]
                    },
                    "jumpInfo": {
                        "userName": "gh_935b85261f35@app",
                        "relativeURL": "/page/detail/detail?q=%E7%9C%BC%E6%B3%AA"
                    }
                },
                {
                    "title": "Unrelated article",
                    "docUrl": "https://mp.weixin.qq.com/s/xyz",
                    "digest": "Should be filtered out"
                }
            ]
        });
        let mut n_items = Vec::new();
        let mut n_sugs = Vec::new();
        let mut n_rel = Vec::new();
        extract_search_json_full(&native_wxindex_val, "wxindex", &mut n_items, &mut n_sugs, &mut n_rel);
        assert_eq!(n_items.len(), 1);
        assert_eq!(n_items[0].item_type.as_deref(), Some("wxindex"));
        assert_eq!(n_items[0].title, "眼泪 - 微信指数");
        assert_eq!(n_items[0].index_value, Some(12185331));
        assert_eq!(n_items[0].index_series, vec![13123674, 12185331]);
        assert_eq!(n_items[0].index_timestamps, vec![1765814400, 1765900800]);
        assert_eq!(n_items[0].index_date_label.as_deref(), Some("12月17日指数"));
        assert_eq!(n_items[0].index_rate_sign, Some(-1));
        assert!(n_items[0].index_day_rate.as_deref().unwrap_or("").contains("7.15%"));
        assert_eq!(n_items[0].weapp_path.as_deref(), Some("/page/detail/detail?q=%E7%9C%BC%E6%B3%AA"));
        assert_eq!(n_items[0].weapp_app_id.as_deref(), Some("wxc026e7662ec26a3a"));

        let str_idx_val = serde_json::json!({
            "title": "微信指数",
            "wxindex_str": "-1,1000,1500"
        });
        let mut s_items = Vec::new();
        let mut s_sugs = Vec::new();
        let mut s_rel = Vec::new();
        extract_search_json_full(&str_idx_val, "wxindex", &mut s_items, &mut s_sugs, &mut s_rel);
        assert_eq!(s_items.len(), 1);
        assert_eq!(s_items[0].index_series, vec![1000, 1500]);
        assert_eq!(s_items[0].index_value, Some(1500));
        assert_eq!(s_items[0].index_rate_sign, Some(1));

        // Regression: top-level searchweb multi-section response with `data[*].count` must NOT
        // fabricate a fake 12-day index card with value=1 or abort recursion into nested items.
        let mut real_points = Vec::new();
        let base_ts: u64 = 1763827200; // 2025-11-23 UTC+8
        for i in 0..30u64 {
            let val = if i == 29 { 12_482_195 } else { 10_000_000 + i * 50_000 };
            real_points.push(serde_json::json!({
                "timestamp": base_ts + i * 86_400,
                "index": val
            }));
        }
        let multi_section_val = serde_json::json!({
            "ret": 0,
            "data": [
                { "type": 1, "count": 1, "items": [{ "title": "noise", "score": 99 }] },
                {
                    "type": 1058,
                    "count": 1,
                    "items": [{
                        "title": "眼泪 - 微信指数",
                        "source": {
                            "data": real_points,
                            "dayRate": "6.90%"
                        }
                    }]
                },
                { "type": 2, "count": 4, "items": [] },
                { "type": 3, "count": 2, "items": [] },
                { "type": 4, "count": 1, "items": [] },
                { "type": 5, "count": 1, "items": [] },
                { "type": 6, "count": 1, "items": [] },
                { "type": 7, "count": 1, "items": [] },
                { "type": 8, "count": 1, "items": [] },
                { "type": 9, "count": 1, "items": [] },
                { "type": 10, "count": 1, "items": [] },
                { "type": 11, "count": 1, "items": [] }
            ]
        });
        let mut m_items = Vec::new();
        let mut m_sugs = Vec::new();
        let mut m_rel = Vec::new();
        extract_search_json_full(&multi_section_val, "wxindex", &mut m_items, &mut m_sugs, &mut m_rel);
        assert_eq!(m_items.len(), 1);
        assert_eq!(m_items[0].index_value, Some(12_482_195));
        assert_eq!(m_items[0].index_series.len(), 30);
        assert_eq!(m_items[0].index_day_rate.as_deref(), Some("6.90%"));

        // Regression: H5ExtTransfer wraps `Json` string containing data[*].items[*].subItems[0] (type 1058)
        let inner_json = serde_json::json!({
            "data": [
                {
                    "type": 1,
                    "count": 1,
                    "items": [{
                        "docID": "wxidx_1",
                        "subItems": [{
                            "type": 1058,
                            "title": "眼泪 - 微信指数",
                            "data": real_points
                        }]
                    }]
                }
            ]
        })
        .to_string();
        let h5_wrapped = serde_json::json!({ "Json": inner_json });
        let mut h_items = Vec::new();
        let mut h_sugs = Vec::new();
        let mut h_rel = Vec::new();
        extract_search_json_full(&h5_wrapped, "wxindex", &mut h_items, &mut h_sugs, &mut h_rel);
        assert_eq!(h_items.len(), 1);
        assert_eq!(h_items[0].index_value, Some(12_482_195));
        assert_eq!(h_items[0].index_series.len(), 30);

        // Regression: JSON-string-encoded data array inside card source
        let json_str_arr = serde_json::json!({
            "title": "眼泪 - 微信指数",
            "data": serde_json::json!(real_points).to_string()
        });
        let mut js_items = Vec::new();
        let mut js_sugs = Vec::new();
        let mut js_rel = Vec::new();
        extract_search_json_full(&json_str_arr, "wxindex", &mut js_items, &mut js_sugs, &mut js_rel);
        assert_eq!(js_items.len(), 1);
        assert_eq!(js_items[0].index_value, Some(12_482_195));
        assert_eq!(js_items[0].index_series.len(), 30);

        // Regression: teach.bundle.js group_wxindex with wxindex_str
        let group_wx = serde_json::json!({
            "title": "眼泪",
            "group_wxindex": [{
                "query": "眼泪",
                "wxindex_str": "1000000,1200000,1500000"
            }]
        });
        let mut g_items = Vec::new();
        let mut g_sugs = Vec::new();
        let mut g_rel = Vec::new();
        extract_search_json_full(&group_wx, "wxindex", &mut g_items, &mut g_sugs, &mut g_rel);
        assert_eq!(g_items.len(), 1);
        assert_eq!(g_items[0].index_value, Some(1_500_000));
        assert_eq!(g_items[0].index_series, vec![1_000_000, 1_200_000, 1_500_000]);

        // TopStory WebRecommendRequest / Response & SearchRecommendFlowReq / Resp
        let wr_req = encode_web_recommend_request(0, 100202, 21, 15, "ts-1", "tss-1").unwrap();
        let wrf = p::decode(&wr_req).unwrap();
        assert_eq!(opt_u32(&wrf, 6).unwrap(), Some(21));
        assert_eq!(opt_u32(&wrf, 13).unwrap(), Some(100202));
        let wr_json = serde_json::json!({
            "data": [{
                "docId": "doc_1",
                "title": "TopStory Article",
                "digest": "Summary text",
                "docUrl": "https://mp.weixin.qq.com/s/test",
                "source": "TechDaily",
                "wowCount": 42,
                "friendList": [{"nickName": "Bob", "headImgUrl": "https://wx.qlogo.cn/b.jpg"}]
            }]
        })
        .to_string();
        let wr_resp = p::message(&[p::bytes(1, &base_ok), p::uint(3, 15), p::bytes(4, wr_json.as_bytes())]).unwrap();
        let dec_wr = decode_web_recommend_response(&wr_resp).unwrap();
        assert_eq!(dec_wr.items.len(), 1);
        assert_eq!(dec_wr.items[0].doc_id, "doc_1");
        assert_eq!(dec_wr.items[0].friend_names, vec!["Bob"]);

        let srf_req = encode_search_recommend_flow_req(&base_req_for(&st, true).unwrap(), 53, None, 1).unwrap();
        let srff = p::decode(&srf_req).unwrap();
        assert_eq!(opt_u32(&srff, 2).unwrap(), Some(53));
        let ft_req = encode_finder_topstory_flow_req(&st, true, None, 0, 0).unwrap();
        assert_eq!(opt_u32(&p::decode(&ft_req).unwrap(), 11).unwrap(), Some(0));

        // GetRecommendFeedsReq / Resp (CGI 4326)
        let rfeeds_req = encode_recommend_feeds_v2_req(&st, true, 1, None).unwrap();
        let rff = p::decode(&rfeeds_req).unwrap();
        assert_eq!(opt_u32(&rff, 2).unwrap(), Some(1));
        let biz_info = p::message(&[p::bytes(1, b"gh_tech"), p::bytes(2, "TechBiz".as_bytes())]).unwrap();
        let item_msg = p::message(&[
            p::bytes(1, "Weekly Digest".as_bytes()),
            p::bytes(2, "Summary".as_bytes()),
            p::bytes(3, b"https://mp.weixin.qq.com/s/biz1"),
        ])
        .unwrap();
        let rec_item = p::message(&[p::bytes(1, &biz_info), p::bytes(2, &item_msg)]).unwrap();
        let rec_card = p::message(&[p::bytes(2, &rec_item), p::bytes(9, "1 friend read".as_bytes())]).unwrap();
        let rfeeds_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &rec_card), p::bytes(5, b"buf1")]).unwrap();
        let dec_rfeeds = decode_recommend_feeds_v2_resp(&rfeeds_resp).unwrap();
        assert_eq!(dec_rfeeds.items.len(), 1);
        assert_eq!(dec_rfeeds.items[0].source, "TechBiz");
        assert!(dec_rfeeds.has_more);

        // Colike block list (CGI 2748 / 2859)
        let cbl_req = encode_get_colike_block_list_req(1, 0, 42).unwrap();
        let cblf = p::decode(&cbl_req).unwrap();
        assert_eq!(opt_u32(&cblf, 1).unwrap(), Some(1));
        assert_eq!(opt_u64(&cblf, 3).unwrap(), Some(42));
        let cbl_item = p::message(&[p::bytes(1, b"wxid_hidden")]).unwrap();
        let cbl_resp = p::message(&[
            p::bytes(1, &base_ok),
            p::bytes(2, &cbl_item),
            p::uint(3, 0),
            p::uint(6, 99),
        ])
        .unwrap();
        let (hidden_users, cont, ver, _) = decode_get_colike_block_list_resp(&cbl_resp).unwrap();
        assert_eq!(hidden_users, vec!["wxid_hidden"]);
        assert!(!cont);
        assert_eq!(ver, 99);
        let blk_req = encode_colike_block_req(1, &["wxid_hidden".to_owned()]).unwrap();
        assert!(opt_bytes(&p::decode(&blk_req).unwrap(), 1).unwrap().is_some());

        // Ting user config & sync (CGI 7324/7183/10541)
        let ucfg = TingUserConfig {
            is_personalized_recommend: true,
            is_auto_play_relate_video: true,
            is_show_in_dropdown: true,
            use_sq_url_in_mobile_network: false,
            is_shared_listen_radio_visible_to_friend: true,
        };
        let ucfg_bytes = encode_ting_user_config_msg(&ucfg).unwrap();
        assert_eq!(decode_ting_user_config_msg(&p::decode(&ucfg_bytes).unwrap()), ucfg);
        let jump = p::message(&[p::uint(1, 1), p::bytes(2, b"lid_sync_1")]).unwrap();
        let sync_item = p::message(&[
            p::bytes(1, b"sync_1"),
            p::bytes(3, "Morning Mix".as_bytes()),
            p::bytes(8, &jump),
        ])
        .unwrap();
        let sync_resp = p::message(&[p::bytes(1, &base_ok), p::bytes(2, &sync_item), p::bytes(4, b"sbuf")]).unwrap();
        let (sync_items, sync_buf) = decode_ting_sync_response(&p::decode(&sync_resp).unwrap());
        assert_eq!(sync_items.len(), 1);
        assert_eq!(sync_items[0].listen_id.as_deref(), Some("lid_sync_1"));
        assert!(sync_buf.is_some());

        // Step 1/4/6 regressions: Finder mediaType==4 + URL normalization, MMListenItem recommendInfo, and DiscoverItem ctx preference.
        assert_eq!(
            normalize_finder_cdn_url("http://wxapp.tc.qq.com/video/1.mp4?enc=1"),
            "https://finder.video.qq.com/video/1.mp4?enc=1"
        );
        assert_eq!(
            join_finder_token("https://finder.video.qq.com/v.mp4", "token=abc"),
            "https://finder.video.qq.com/v.mp4?token=abc"
        );
        assert_eq!(
            join_finder_token("https://finder.video.qq.com/v.mp4?a=1", "?token=abc"),
            "https://finder.video.qq.com/v.mp4?a=1&token=abc"
        );
        let m_img = p::message(&[
            p::bytes(1, b"http://wxapp.tc.qq.com/img.jpg"),
            p::uint(3, 2),
        ])
        .unwrap();
        let m_vid = p::message(&[
            p::bytes(1, b"http://wxapp.tc.qq.com/v.mp4"),
            p::uint(3, 4),
            p::uint(4, 33),
            p::bytes(12, b"12345678"),
            p::bytes(13, b"&token=xyz"),
        ])
        .unwrap();
        let fdesc = p::message(&[
            p::bytes(1, "视频正文".as_bytes()),
            p::bytes(2, &m_img),
            p::bytes(2, &m_vid),
        ])
        .unwrap();
        let fobj = p::message(&[
            p::uint(1, 555666),
            p::bytes(2, "作者".as_bytes()),
            p::bytes(4, &fdesc),
        ])
        .unwrap();
        let fdec = decode_finder_object(&fobj).unwrap();
        assert_eq!(
            fdec.media_url.as_deref(),
            Some("https://finder.video.qq.com/v.mp4?token=xyz")
        );
        assert_eq!(fdec.decode_key.as_deref(), Some("12345678"));
        assert_eq!(fdec.duration_secs, 33);

        // MMListenItem tag 3 recommendInfo is preserved during decode_mm_listen_item
        let litem = p::message(&[
            p::bytes(1, b"lid_with_rec"),
            p::bytes(3, &frec),
            p::bytes(13, "告白气球".as_bytes()),
            p::bytes(14, "周杰伦".as_bytes()),
        ])
        .unwrap();
        let decoded_li = decode_mm_listen_item(&p::decode(&litem).unwrap()).unwrap();
        assert_eq!(decoded_li.friend_nickname.as_deref(), Some("小红"));
        assert_eq!(decoded_li.friend_comment.as_deref(), Some("好听"));
        assert!(recommend_info_has_server_ctx(Some(&rep_rec)));
    }
}
