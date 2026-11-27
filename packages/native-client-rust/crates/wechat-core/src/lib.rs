//! Account coordination, durable intents and profile application barriers.
mod account_network;
mod async_bridge;
mod business_contacts;
pub mod call_types;

pub mod calls;
mod format;
mod forwarded;
mod links;
pub use links::{LinkCard, ShareSendRequest};
mod locations;
pub use locations::{LocationCard, LocationCoordinateSystem};
mod media;
mod mention_send;
pub use mention_send::{TextMentionPosition, TextMentions};
pub mod media_types;
#[cfg(test)]
mod native_compat_tests;
mod pagination;
mod peer_classification;
#[cfg(test)]
mod peer_classification_tests;
pub use peer_classification::{
    PeerApplication, PeerBusinessKind, PeerCategory, PeerClassification, PeerNamespace, PeerOpenIm,
    PeerWording,
};
mod profile;
mod quote_send;
mod quotes;
mod read_view;
pub use read_view::ReadTimings;
mod long_link;
mod sticker_control;
mod sticker_handle;
mod sticker_metadata_cache;
pub use sticker_handle::{StickerAccount, StickerId, StickerPackId, StickerPreparationId};
mod sticker_types;
mod stickers;
pub use quote_send::QuoteSendReference;
pub use sticker_types::*;
mod recall_evidence;
mod recalls;
mod chatlog_features;
pub use chatlog_features::{
    decode_sticker_bytes, StickerFetchRequest, WcdbRemoteCdnCandidate, WcdbRemoteMediaRequest,
    WcdbRemoteMediaResult,
};
mod push_summary;
pub use push_summary::{evaluate_keyword_push_match, split_rule_items};
mod thread_summaries;
pub use media_types::*;
mod runtime;
pub mod upstream;
pub use pagination::*;
pub use profile::*;
pub use runtime::*;
pub use wechat_store::{Account, Store};

use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, OnceLock},
};

type ServerIdIndex = BTreeMap<String, BTreeSet<i64>>;

impl Core {
    /// Total server-backed messages in this account's official profile, cached by profile generation.
    pub fn profile_total_message_count(&self, account: &str) -> anyhow::Result<Option<i64>> {
        type CountCache = BTreeMap<String, (String, i64)>;
        static COUNTS: OnceLock<Mutex<CountCache>> = OnceLock::new();

        let reader = match self.profile_reader(account) {
            Ok(reader) => reader,
            Err(_) => return Ok(None),
        };
        let generation = reader.generation();
        let cache = COUNTS.get_or_init(Default::default);
        if let Some(count) = cache.lock().ok().and_then(|counts| {
            counts
                .get(account)
                .filter(|(cached_generation, _)| cached_generation == generation)
                .map(|(_, count)| *count)
        }) {
            return Ok(Some(count));
        }

        let count = reader.total_message_count()?;
        if let Ok(mut counts) = cache.lock() {
            if counts.len() >= 32 && !counts.contains_key(account) {
                counts.pop_first();
            }
            counts.insert(account.to_owned(), (generation.to_owned(), count));
        }
        Ok(Some(count))
    }

    /// Server-backed message ID index for this account's official profile, cached by profile generation.
    pub fn profile_server_id_index(
        &self,
        account: &str,
    ) -> anyhow::Result<Option<Arc<ServerIdIndex>>> {
        type IndexCache = BTreeMap<String, (String, Arc<ServerIdIndex>)>;
        static INDEXES: OnceLock<Mutex<IndexCache>> = OnceLock::new();

        let Ok(reader) = self.profile_reader(account) else {
            return Ok(None);
        };
        let generation = reader.generation();
        let mut indexes = INDEXES
            .get_or_init(Default::default)
            .lock()
            .map_err(|_| anyhow::anyhow!("profile server ID index lock poisoned"))?;
        if let Some((cached_generation, index)) = indexes.get(account) {
            if cached_generation == generation {
                return Ok(Some(Arc::clone(index)));
            }
        }

        let index = Arc::new(reader.server_id_index()?);
        if indexes.len() >= 64 && !indexes.contains_key(account) {
            indexes.pop_first();
        }
        indexes.insert(account.to_owned(), (generation.to_owned(), Arc::clone(&index)));
        Ok(Some(index))
    }
}
