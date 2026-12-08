//! Decoupled Favorites (收藏) protocol crate built on upstream `wechat-protocol`
//! and `wechat-ext-rpc`.

mod crypto_helpers;
mod favorites;
pub mod favorites_account;

pub use favorites::*;
pub use favorites_account::FavoritesRpcClient;
