//! Persistent local recall retention snapshots and group mention index.
use crate::Store;
use anyhow::{bail, Result};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Maximum retained recall snapshots per account before oldest entries are trimmed.
pub const MAX_RECALLED_SNAPSHOTS: i64 = 5_000;
/// Maximum retained mention records per account.
pub const MAX_MENTION_RECORDS: i64 = 20_000;
/// Maximum summary length stored in a mention record.
const MAX_MENTION_SUMMARY_CHARS: usize = 2_000;

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct RecalledSnapshot {
    pub thread_id: String,
    pub server_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub message_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sender_id: Option<String>,
    #[serde(rename = "type")]
    pub message_type: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub app_message_type: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub original_body: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable, type = "unknown | null")]
    pub original_quote: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable, type = "unknown | null")]
    pub original_link: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable, type = "unknown | null")]
    pub media_summary: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable, type = "number | null")]
    pub created_at: Option<i64>,
    pub captured_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct MentionRecord {
    #[ts(type = "number")]
    pub id: i64,
    pub thread_id: String,
    pub server_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub message_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional = nullable)]
    pub sender_id: Option<String>,
    /// `direct` when this account was explicitly mentioned, or `all` for `@all`.
    pub mention_kind: String,
    pub summary: String,
    #[ts(type = "number")]
    pub created_at: i64,
    /// `agent` for protocol-synced messages or `wcdb` for native macOS WCDB sync.
    pub source: String,
    pub indexed_at: String,
}

#[derive(Debug, Clone, Default, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MentionQuery {
    /// Optional filter: `direct` or `all`.
    pub kind: Option<String>,
    /// Optional thread ID filter.
    pub thread_id: Option<String>,
    /// Optional case-insensitive substring search on summary, thread ID, or sender ID.
    #[serde(alias = "search")]
    pub query: Option<String>,
    /// Maximum records per page (1..=100, default 50).
    pub limit: Option<usize>,
    /// Opaque cursor returned as `nextCursor` from a previous page (`createdAt:id`).
    pub cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, ts_rs::TS, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct MentionPage {
    pub items: Vec<MentionRecord>,
    #[ts(type = "number")]
    pub total: i64,
    pub has_more: bool,
    pub next_cursor: Option<String>,
}

fn truncate_chars(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_owned();
    }
    text.chars().take(max).collect()
}

fn parse_cursor(cursor: &str) -> Result<(i64, i64)> {
    let Some((ts, id)) = cursor.split_once(':') else {
        bail!("invalid_cursor");
    };
    let ts = ts.parse::<i64>().map_err(|_| anyhow::anyhow!("invalid_cursor"))?;
    let id = id.parse::<i64>().map_err(|_| anyhow::anyhow!("invalid_cursor"))?;
    if id <= 0 {
        bail!("invalid_cursor");
    }
    Ok((ts, id))
}

impl Store {
    /// Persist a snapshot of a message right before recall projection clears it.
    /// Existing snapshots for the same `(thread_id, server_id)` are preserved
    /// so a later placeholder row cannot overwrite the real original content.
    pub fn save_recalled_snapshot(
        &self,
        account: &str,
        snapshot: &RecalledSnapshot,
    ) -> Result<bool> {
        if snapshot.thread_id.is_empty() || snapshot.server_id.is_empty() {
            bail!("invalid_recall_snapshot");
        }
        let quote_json = snapshot
            .original_quote
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let link_json = snapshot
            .original_link
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let media_json = snapshot
            .media_summary
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        self.control(account, |db| {
            let tx = db.transaction()?;
            let inserted = tx.execute(
                "INSERT OR IGNORE INTO recalled_snapshots(\
                    thread_id,server_id,message_id,sender_id,message_type,app_message_type,\
                    original_body,original_quote_json,original_link_json,media_summary_json,\
                    created_at,captured_at\
                ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)",
                params![
                    snapshot.thread_id,
                    snapshot.server_id,
                    snapshot.message_id,
                    snapshot.sender_id,
                    snapshot.message_type,
                    snapshot.app_message_type,
                    snapshot.original_body,
                    quote_json,
                    link_json,
                    media_json,
                    snapshot.created_at,
                    snapshot.captured_at,
                ],
            )?;
            if inserted == 1 {
                tx.execute(
                    "DELETE FROM recalled_snapshots WHERE rowid IN (\
                        SELECT rowid FROM recalled_snapshots ORDER BY captured_at DESC LIMIT -1 OFFSET ?1\
                    )",
                    [MAX_RECALLED_SNAPSHOTS],
                )?;
            }
            tx.commit()?;
            Ok(inserted == 1)
        })
    }

    pub fn recalled_snapshot(
        &self,
        account: &str,
        thread_id: &str,
        server_id: &str,
    ) -> Result<Option<RecalledSnapshot>> {
        self.control(account, |db| {
            let row = db
                .query_row(
                    "SELECT thread_id,server_id,message_id,sender_id,message_type,app_message_type,\
                            original_body,original_quote_json,original_link_json,media_summary_json,\
                            created_at,captured_at \
                     FROM recalled_snapshots WHERE thread_id=?1 AND server_id=?2",
                    params![thread_id, server_id],
                    row_to_snapshot,
                )
                .optional()?;
            Ok(row)
        })
    }

    pub fn recalled_snapshots_batch(
        &self,
        account: &str,
        targets: &[(String, String)],
    ) -> Result<std::collections::BTreeMap<(String, String), RecalledSnapshot>> {
        if targets.is_empty() {
            return Ok(Default::default());
        }
        anyhow::ensure!(targets.len() <= 200, "invalid_recall_query");
        self.control(account, |db| {
            let mut result = std::collections::BTreeMap::new();
            let mut stmt = db.prepare(
                "SELECT thread_id,server_id,message_id,sender_id,message_type,app_message_type,\
                        original_body,original_quote_json,original_link_json,media_summary_json,\
                        created_at,captured_at \
                 FROM recalled_snapshots WHERE thread_id=?1 AND server_id=?2",
            )?;
            for (thread, server) in targets {
                if let Some(snap) = stmt
                    .query_row(params![thread, server], row_to_snapshot)
                    .optional()?
                {
                    result.insert((thread.clone(), server.clone()), snap);
                }
            }
            Ok(result)
        })
    }

    pub fn list_recalled_snapshots(
        &self,
        account: &str,
        thread_id: Option<&str>,
        limit: usize,
    ) -> Result<Vec<RecalledSnapshot>> {
        if !(1..=200).contains(&limit) {
            bail!("invalid_request");
        }
        self.control(account, |db| {
            let items = if let Some(thread) = thread_id {
                let mut stmt = db.prepare(
                    "SELECT thread_id,server_id,message_id,sender_id,message_type,app_message_type,\
                            original_body,original_quote_json,original_link_json,media_summary_json,\
                            created_at,captured_at \
                     FROM recalled_snapshots WHERE thread_id=?1 ORDER BY captured_at DESC LIMIT ?2",
                )?;
                let rows = stmt.query_map(params![thread, limit as i64], row_to_snapshot)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                let mut stmt = db.prepare(
                    "SELECT thread_id,server_id,message_id,sender_id,message_type,app_message_type,\
                            original_body,original_quote_json,original_link_json,media_summary_json,\
                            created_at,captured_at \
                     FROM recalled_snapshots ORDER BY captured_at DESC LIMIT ?1",
                )?;
                let rows = stmt.query_map(params![limit as i64], row_to_snapshot)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            Ok(items)
        })
    }

    /// Upsert a group mention record deduplicated by `(thread_id, server_id)`.
    #[allow(clippy::too_many_arguments)]
    pub fn upsert_mention_record(
        &self,
        account: &str,
        thread_id: &str,
        server_id: &str,
        message_id: Option<&str>,
        sender_id: Option<&str>,
        mention_kind: &str,
        summary: &str,
        created_at: i64,
        source: &str,
    ) -> Result<bool> {
        if thread_id.is_empty()
            || server_id.is_empty()
            || !matches!(mention_kind, "direct" | "all")
        {
            bail!("invalid_mention_record");
        }
        let summary = truncate_chars(summary, MAX_MENTION_SUMMARY_CHARS);
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            let tx = db.transaction()?;
            let changed = tx.execute(
                "INSERT INTO mention_records(\
                    thread_id,server_id,message_id,sender_id,mention_kind,summary,created_at,source,indexed_at\
                ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9) \
                ON CONFLICT(thread_id, server_id) DO UPDATE SET \
                    message_id=COALESCE(mention_records.message_id, excluded.message_id), \
                    sender_id=COALESCE(mention_records.sender_id, excluded.sender_id), \
                    mention_kind=CASE WHEN mention_records.mention_kind='direct' OR excluded.mention_kind='direct' THEN 'direct' ELSE 'all' END, \
                    summary=CASE WHEN length(mention_records.summary)=0 THEN excluded.summary ELSE mention_records.summary END",
                params![
                    thread_id,
                    server_id,
                    message_id,
                    sender_id,
                    mention_kind,
                    summary,
                    created_at,
                    source,
                    now,
                ],
            )?;
            if changed > 0 {
                tx.execute(
                    "DELETE FROM mention_records WHERE id IN (\
                        SELECT id FROM mention_records ORDER BY created_at DESC, id DESC LIMIT -1 OFFSET ?1\
                    )",
                    [MAX_MENTION_RECORDS],
                )?;
            }
            tx.commit()?;
            Ok(changed > 0)
        })
    }

    pub fn list_mention_records(&self, account: &str, query: &MentionQuery) -> Result<MentionPage> {
        let limit = query.limit.unwrap_or(50);
        if !(1..=100).contains(&limit) {
            bail!("invalid_request");
        }
        if let Some(kind) = &query.kind {
            if !matches!(kind.as_str(), "direct" | "all") {
                bail!("invalid_request");
            }
        }
        if let Some(q) = &query.query {
            if q.len() > 512 {
                bail!("invalid_request");
            }
        }
        let cursor = query.cursor.as_deref().map(parse_cursor).transpose()?;
        let search_pattern = query
            .query
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| format!("%{}%", s.to_lowercase()));

        self.control(account, |db| {
            let mut conditions = Vec::new();
            let mut count_params: Vec<rusqlite::types::Value> = Vec::new();

            if let Some(kind) = &query.kind {
                conditions.push(format!("mention_kind = ?{}", count_params.len() + 1));
                count_params.push(kind.clone().into());
            }
            if let Some(thread_id) = &query.thread_id {
                conditions.push(format!("thread_id = ?{}", count_params.len() + 1));
                count_params.push(thread_id.clone().into());
            }
            if let Some(pattern) = &search_pattern {
                let idx = count_params.len() + 1;
                conditions.push(format!(
                    "(lower(summary) LIKE ?{idx} OR lower(thread_id) LIKE ?{idx} OR lower(COALESCE(sender_id,'')) LIKE ?{idx})"
                ));
                count_params.push(pattern.clone().into());
            }

            let where_clause = if conditions.is_empty() {
                String::new()
            } else {
                format!("WHERE {}", conditions.join(" AND "))
            };
            let total: i64 = db.query_row(
                &format!("SELECT count(*) FROM mention_records {where_clause}"),
                rusqlite::params_from_iter(count_params.iter()),
                |r| r.get(0),
            )?;

            let mut page_conditions = conditions;
            let mut page_params = count_params;
            if let Some((cursor_ts, cursor_id)) = cursor {
                let ts_idx = page_params.len() + 1;
                let id_idx = page_params.len() + 2;
                page_conditions.push(format!(
                    "(created_at < ?{ts_idx} OR (created_at = ?{ts_idx} AND id < ?{id_idx}))"
                ));
                page_params.push(cursor_ts.into());
                page_params.push(cursor_id.into());
            }
            let page_where = if page_conditions.is_empty() {
                String::new()
            } else {
                format!("WHERE {}", page_conditions.join(" AND "))
            };
            let limit_idx = page_params.len() + 1;
            page_params.push(((limit + 1) as i64).into());

            let sql = format!(
                "SELECT id,thread_id,server_id,message_id,sender_id,mention_kind,summary,created_at,source,indexed_at \
                 FROM mention_records {page_where} \
                 ORDER BY created_at DESC, id DESC LIMIT ?{limit_idx}"
            );
            let mut stmt = db.prepare(&sql)?;
            let mut items: Vec<MentionRecord> = stmt
                .query_map(rusqlite::params_from_iter(page_params.iter()), |r| {
                    Ok(MentionRecord {
                        id: r.get(0)?,
                        thread_id: r.get(1)?,
                        server_id: r.get(2)?,
                        message_id: r.get(3)?,
                        sender_id: r.get(4)?,
                        mention_kind: r.get(5)?,
                        summary: r.get(6)?,
                        created_at: r.get(7)?,
                        source: r.get(8)?,
                        indexed_at: r.get(9)?,
                    })
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;

            let has_more = items.len() > limit;
            if has_more {
                items.truncate(limit);
            }
            let next_cursor = if has_more {
                items.last().map(|last| format!("{}:{}", last.created_at, last.id))
            } else {
                None
            };
            Ok(MentionPage {
                items,
                total,
                has_more,
                next_cursor,
            })
        })
    }
}

fn row_to_snapshot(r: &rusqlite::Row<'_>) -> rusqlite::Result<RecalledSnapshot> {
    let quote_raw: Option<String> = r.get(7)?;
    let link_raw: Option<String> = r.get(8)?;
    let media_raw: Option<String> = r.get(9)?;
    Ok(RecalledSnapshot {
        thread_id: r.get(0)?,
        server_id: r.get(1)?,
        message_id: r.get(2)?,
        sender_id: r.get(3)?,
        message_type: r.get(4)?,
        app_message_type: r.get(5)?,
        original_body: r.get(6)?,
        original_quote: quote_raw.and_then(|s| serde_json::from_str(&s).ok()),
        original_link: link_raw.and_then(|s| serde_json::from_str(&s).ok()),
        media_summary: media_raw.and_then(|s| serde_json::from_str(&s).ok()),
        created_at: r.get(10)?,
        captured_at: r.get(11)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (tempfile::TempDir, Store) {
        let t = tempfile::tempdir().unwrap();
        let store = Store::open(&t.path().join("data")).unwrap();
        store.create_account("acc").unwrap();
        (t, store)
    }

    #[test]
    fn recalled_snapshot_is_immutable_once_captured() {
        let (_t, store) = setup();
        let snap = RecalledSnapshot {
            thread_id: "peer_a".into(),
            server_id: "10001".into(),
            message_id: Some("msg_1".into()),
            sender_id: Some("peer_a".into()),
            message_type: 1,
            app_message_type: None,
            original_body: Some("secret original text".into()),
            original_quote: None,
            original_link: None,
            media_summary: None,
            created_at: Some(1700000000),
            captured_at: "2026-11-26T00:00:00Z".into(),
        };
        assert!(store.save_recalled_snapshot("acc", &snap).unwrap());
        let mut overwrite = snap.clone();
        overwrite.original_body = Some("[Message recalled]".into());
        assert!(!store.save_recalled_snapshot("acc", &overwrite).unwrap());
        let loaded = store
            .recalled_snapshot("acc", "peer_a", "10001")
            .unwrap()
            .unwrap();
        assert_eq!(loaded.original_body.as_deref(), Some("secret original text"));
    }

    #[test]
    fn mention_records_deduplicate_and_paginate_with_filters() {
        let (_t, store) = setup();
        store
            .upsert_mention_record(
                "acc",
                "room1@chatroom",
                "101",
                Some("m1"),
                Some("alice"),
                "all",
                "@所有人 明早开会",
                1000,
                "agent",
            )
            .unwrap();
        // Upgrading kind from `all` to `direct` on the same message keeps one row.
        store
            .upsert_mention_record(
                "acc",
                "room1@chatroom",
                "101",
                Some("m1"),
                Some("alice"),
                "direct",
                "@我 明早开会",
                1000,
                "wcdb",
            )
            .unwrap();
        store
            .upsert_mention_record(
                "acc",
                "room2@chatroom",
                "102",
                Some("m2"),
                Some("bob"),
                "all",
                "@所有人 发布了新版本",
                2000,
                "agent",
            )
            .unwrap();

        let page1 = store
            .list_mention_records(
                "acc",
                &MentionQuery {
                    limit: Some(1),
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(page1.total, 2);
        assert!(page1.has_more);
        assert_eq!(page1.items[0].server_id, "102");

        let page2 = store
            .list_mention_records(
                "acc",
                &MentionQuery {
                    limit: Some(1),
                    cursor: page1.next_cursor,
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(!page2.has_more);
        assert_eq!(page2.items[0].server_id, "101");
        assert_eq!(page2.items[0].mention_kind, "direct");
    }
}
