//! Canonical WeChat app-message type & subtype constants aligned with upstream
//! `agent-wechat` 4.0.0-beta.2 (`#993`).

pub const APP_MSG_TYPE: i32 = 49;
pub const SYSTEM_CONTROL_TYPE: i32 = 10002;
pub const PAT_LOCAL_TYPE: u64 = (62u64 << 32) | 49;

pub mod subtype {
    pub const FILE: i32 = 6;
    pub const FILE_VARIANT: i32 = 130;
    pub const SHARED_STICKER: i32 = 8;
    pub const CHAT_HISTORY: i32 = 19;
    pub const CHAT_HISTORY_VARIANT: i32 = 40;
    pub const MINI_PROGRAM_CARD: i32 = 33;
    pub const MINI_PROGRAM_SHARE: i32 = 36;
    pub const CHANNELS_CARD: i32 = 50;
    pub const CHANNELS_FEED: i32 = 51;
    pub const GROUP_NOTE: i32 = 53;
    pub const PAT: i32 = 62;
    pub const FILE_UPLOAD_NOTICE: i32 = 74;
    pub const FILE_UPLOAD_NOTICE_VARIANT: i32 = 131;
    pub const GROUP_AA: i32 = 1001;
    pub const TRANSFER: i32 = 2000;
    pub const RED_PACKET: i32 = 2001;
    pub const PAYMENT_RECEIPT: i32 = 2002;
    pub const PAYMENT_NOTICE: i32 = 2011;
}

/// Human-readable fallback label for an empty-text app-message subtype.
pub fn app_subtype_label(subtype: i32) -> Option<&'static str> {
    match subtype {
        subtype::FILE | subtype::FILE_VARIANT => Some("[File]"),
        subtype::SHARED_STICKER => Some("[Sticker]"),
        subtype::CHAT_HISTORY | subtype::CHAT_HISTORY_VARIANT => Some("[Chat History]"),
        subtype::MINI_PROGRAM_CARD | subtype::MINI_PROGRAM_SHARE => Some("[Mini Program]"),
        subtype::CHANNELS_CARD => Some("[Channels contact card]"),
        subtype::CHANNELS_FEED => Some("[Channels]"),
        subtype::GROUP_NOTE => Some("[Group Note]"),
        subtype::FILE_UPLOAD_NOTICE | subtype::FILE_UPLOAD_NOTICE_VARIANT => {
            Some("[File uploading]")
        }
        _ => None,
    }
}
