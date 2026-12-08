//! Decoupled Moments (朋友圈) protocol crate built on upstream `wechat-protocol`
//! and `wechat-ext-rpc`.

pub mod cdn_config;
pub mod crypto_helpers;
mod moments;
pub mod moments_account;

pub use cdn_config::{decode_sns_normal_cdn_config, SnsNormalCdnRoute};
pub use moments::*;
pub use moments_account::MomentsRpcClient;

#[cfg(test)]
mod moments_account_tests;
