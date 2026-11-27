//! Compatibility path for the shared incoming call decoder.

pub use wechat_protocol::calls::system_message::{
    decode_system_control, DecodedCallControl, NotificationFamily,
};
