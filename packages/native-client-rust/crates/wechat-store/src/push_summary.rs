//! Persistent storage for local/remote MCP settings, keyword message push,
//! and scheduled chat summaries (modeled after `chatlog_alpha-private`).
use crate::Store;
use anyhow::{bail, ensure, Result};
use rusqlite::{params, params_from_iter, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

pub const MAX_PUSH_LOGS: i64 = 2_000;
pub const MAX_SUMMARY_JOBS: i64 = 500;
const MAX_SUMMARY_DELIVERIES: i64 = 2_000;
const SUMMARY_JOB_COLUMNS: &str = "id,rule_id,rule_name,window_start,window_end,state,preview,summary_text,summary_json,message_count,delivery_status,error,created_at,updated_at";
const SUMMARY_JOB_FILTER: &str = "WHERE (?1 IS NULL OR rule_id=?1) AND
    (?2 IS NULL OR (?2!='sent' AND delivery_status=?2) OR (?2='sent' AND delivery_status IN ('submitted','partial')))";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct McpAccountSettings {
    pub enabled: bool,
    pub writes_enabled: bool,
    pub local_token: String,
    pub remote_enabled: bool,
    pub remote_token: String,
    pub remote_origin: String,
    pub imported_from_chatlog: bool,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeywordPushConfig {
    pub paused: bool,
    pub keywords: String,
    pub keyword_mode: String,
    pub notify_mode: String,
    pub native_targets: String,
    pub post_url: String,
    pub before_count: i32,
    pub after_count: i32,
    pub forward_all: bool,
    pub forward_contacts: String,
    pub forward_chatrooms: String,
    pub effective_at: i64,
    pub updated_at: String,
}

impl Default for KeywordPushConfig {
    fn default() -> Self {
        Self {
            paused: true,
            keywords: String::new(),
            keyword_mode: "text".into(),
            notify_mode: "post".into(),
            native_targets: String::new(),
            post_url: String::new(),
            before_count: 0,
            after_count: 0,
            forward_all: false,
            forward_contacts: String::new(),
            forward_chatrooms: String::new(),
            effective_at: 0,
            updated_at: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeywordPushLog {
    pub id: i64,
    pub event_key: String,
    pub thread_id: String,
    pub server_id: String,
    pub sender_id: Option<String>,
    pub matched_keyword: String,
    pub channel: String,
    pub target: String,
    pub body_preview: String,
    pub status: String,
    pub error: Option<String>,
    pub created_at: i64,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SummaryLlmConfig {
    pub provider: String,
    pub base_url: String,
    pub model: String,
    pub api_key: String,
    pub updated_at: String,
}

impl Default for SummaryLlmConfig {
    fn default() -> Self {
        Self {
            provider: "deepseek".into(),
            base_url: "https://api.deepseek.com".into(),
            model: "deepseek-chat".into(),
            api_key: String::new(),
            updated_at: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledSummaryRule {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub timezone: String,
    pub schedule: String,
    pub time_hhmm: String,
    pub weekday: i32,
    pub hours: i32,
    pub window_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_start: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_end: Option<String>,
    pub auto_send: bool,
    pub sources: Vec<String>,
    pub recipients: Vec<String>,
    pub focus: String,
    pub combined: bool,
    pub next_at: i64,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledSummaryJob {
    pub id: String,
    pub rule_id: String,
    pub rule_name: String,
    pub window_start: i64,
    pub window_end: i64,
    pub state: String,
    pub preview: bool,
    pub summary_text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary_json: Option<Value>,
    pub message_count: i64,
    pub delivery_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub created_at: i64,
    pub updated_at: String,
    #[serde(default)]
    pub deliveries: Vec<ScheduledSummaryDelivery>,
}

/// One recipient submission attempt for a scheduled summary.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledSummaryDelivery {
    pub id: i64,
    pub job_id: String,
    pub rule_id: String,
    pub rule_name: String,
    pub recipient_id: String,
    pub status: String,
    pub error: Option<String>,
    pub is_test: bool,
    pub sent_at: i64,
    pub created_at: String,
}

/// Optional filters for account-local summary job history.
#[derive(Debug, Clone, Default, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SummaryJobQuery {
    /// Only list jobs for this rule.
    pub rule_id: Option<String>,
    /// Filter by delivery status; sent includes submitted and partial.
    pub delivery_status: Option<String>,
    /// Case-insensitive substring in the rule name, summary, error or recipient ID.
    pub query: Option<String>,
    /// Maximum number of jobs to return (1–200, defaults to 30).
    pub limit: Option<usize>,
}

impl Store {
    // ── MCP Settings ────────────────────────────────────────────────────────

    pub fn load_mcp_settings(&self, account: &str) -> Result<Option<McpAccountSettings>> {
        self.control(account, |db| {
            let row = db
                .query_row(
                    "SELECT enabled,writes_enabled,local_token,remote_enabled,remote_token,remote_origin,imported_from_chatlog,updated_at \
                     FROM mcp_settings WHERE singleton=1",
                    [],
                    |r| {
                        Ok(McpAccountSettings {
                            enabled: r.get::<_, i64>(0)? != 0,
                            writes_enabled: r.get::<_, i64>(1)? != 0,
                            local_token: r.get(2)?,
                            remote_enabled: r.get::<_, i64>(3)? != 0,
                            remote_token: r.get(4)?,
                            remote_origin: r.get(5)?,
                            imported_from_chatlog: r.get::<_, i64>(6)? != 0,
                            updated_at: r.get(7)?,
                        })
                    },
                )
                .optional()?;
            Ok(row)
        })
    }

    pub fn save_mcp_settings(&self, account: &str, cfg: &McpAccountSettings) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            db.execute(
                "INSERT INTO mcp_settings(singleton,enabled,writes_enabled,local_token,remote_enabled,remote_token,remote_origin,imported_from_chatlog,updated_at) \
                 VALUES(1,?1,?2,?3,?4,?5,?6,?7,?8) \
                 ON CONFLICT(singleton) DO UPDATE SET \
                    enabled=excluded.enabled, \
                    writes_enabled=excluded.writes_enabled, \
                    local_token=excluded.local_token, \
                    remote_enabled=excluded.remote_enabled, \
                    remote_token=excluded.remote_token, \
                    remote_origin=excluded.remote_origin, \
                    imported_from_chatlog=excluded.imported_from_chatlog, \
                    updated_at=excluded.updated_at",
                params![
                    i64::from(cfg.enabled),
                    i64::from(cfg.writes_enabled),
                    cfg.local_token,
                    i64::from(cfg.remote_enabled),
                    cfg.remote_token,
                    cfg.remote_origin,
                    i64::from(cfg.imported_from_chatlog),
                    now,
                ],
            )?;
            Ok(())
        })
    }

    // ── Keyword Push Config & Logs ──────────────────────────────────────────

    pub fn load_keyword_push_config(&self, account: &str) -> Result<KeywordPushConfig> {
        self.control(account, |db| {
            let row = db
                .query_row(
                    "SELECT paused,keywords,keyword_mode,notify_mode,native_targets,post_url,before_count,after_count,forward_all,forward_contacts,forward_chatrooms,effective_at,updated_at \
                     FROM keyword_push_config WHERE singleton=1",
                    [],
                    |r| {
                        Ok(KeywordPushConfig {
                            paused: r.get::<_, i64>(0)? != 0,
                            keywords: r.get(1)?,
                            keyword_mode: r.get(2)?,
                            notify_mode: r.get(3)?,
                            native_targets: r.get(4)?,
                            post_url: r.get(5)?,
                            before_count: r.get(6)?,
                            after_count: r.get(7)?,
                            forward_all: r.get::<_, i64>(8)? != 0,
                            forward_contacts: r.get(9)?,
                            forward_chatrooms: r.get(10)?,
                            effective_at: r.get(11)?,
                            updated_at: r.get(12)?,
                        })
                    },
                )
                .optional()?;
            Ok(row.unwrap_or_default())
        })
    }

    pub fn save_keyword_push_config(&self, account: &str, cfg: &KeywordPushConfig) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            db.execute(
                "INSERT INTO keyword_push_config(singleton,paused,keywords,keyword_mode,notify_mode,native_targets,post_url,before_count,after_count,forward_all,forward_contacts,forward_chatrooms,effective_at,updated_at) \
                 VALUES(1,?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13) \
                 ON CONFLICT(singleton) DO UPDATE SET \
                    paused=excluded.paused, \
                    keywords=excluded.keywords, \
                    keyword_mode=excluded.keyword_mode, \
                    notify_mode=excluded.notify_mode, \
                    native_targets=excluded.native_targets, \
                    post_url=excluded.post_url, \
                    before_count=excluded.before_count, \
                    after_count=excluded.after_count, \
                    forward_all=excluded.forward_all, \
                    forward_contacts=excluded.forward_contacts, \
                    forward_chatrooms=excluded.forward_chatrooms, \
                    effective_at=excluded.effective_at, \
                    updated_at=excluded.updated_at",
                params![
                    i64::from(cfg.paused),
                    cfg.keywords,
                    cfg.keyword_mode,
                    cfg.notify_mode,
                    cfg.native_targets,
                    cfg.post_url,
                    cfg.before_count.clamp(0, 20),
                    cfg.after_count.clamp(0, 20),
                    i64::from(cfg.forward_all),
                    cfg.forward_contacts,
                    cfg.forward_chatrooms,
                    cfg.effective_at,
                    now,
                ],
            )?;
            Ok(())
        })
    }

    /// Insert a new keyword push delivery log if `event_key` has never been recorded.
    /// Returns `Ok(Some(id))` if newly inserted (caller should dispatch), or `Ok(None)` if duplicate.
    #[allow(clippy::too_many_arguments)]
    pub fn claim_keyword_push_event(
        &self,
        account: &str,
        event_key: &str,
        thread_id: &str,
        server_id: &str,
        sender_id: Option<&str>,
        matched_keyword: &str,
        channel: &str,
        target: &str,
        body_preview: &str,
        created_at: i64,
    ) -> Result<Option<i64>> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            let tx = db.transaction()?;
            let inserted = tx.execute(
                "INSERT OR IGNORE INTO keyword_push_logs(\
                    event_key,thread_id,server_id,sender_id,matched_keyword,channel,target,body_preview,status,created_at,updated_at\
                ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,'pending',?9,?10)",
                params![
                    event_key,
                    thread_id,
                    server_id,
                    sender_id,
                    matched_keyword,
                    channel,
                    target,
                    body_preview,
                    created_at,
                    now,
                ],
            )?;
            if inserted == 0 {
                return Ok(None);
            }
            let id = tx.last_insert_rowid();
            tx.execute(
                "DELETE FROM keyword_push_logs WHERE id IN (\
                    SELECT id FROM keyword_push_logs ORDER BY created_at DESC, id DESC LIMIT -1 OFFSET ?1\
                )",
                [MAX_PUSH_LOGS],
            )?;
            tx.commit()?;
            Ok(Some(id))
        })
    }

    pub fn update_keyword_push_log(
        &self,
        account: &str,
        id: i64,
        status: &str,
        error: Option<&str>,
    ) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            db.execute(
                "UPDATE keyword_push_logs SET status=?2, error=?3, updated_at=?4 WHERE id=?1",
                params![id, status, error, now],
            )?;
            Ok(())
        })
    }

    pub fn list_keyword_push_logs(
        &self,
        account: &str,
        limit: usize,
    ) -> Result<Vec<KeywordPushLog>> {
        let limit = limit.clamp(1, 200);
        self.control(account, |db| {
            let mut stmt = db.prepare(
                "SELECT id,event_key,thread_id,server_id,sender_id,matched_keyword,channel,target,body_preview,status,error,created_at,updated_at \
                 FROM keyword_push_logs ORDER BY created_at DESC, id DESC LIMIT ?1",
            )?;
            let rows = stmt.query_map([limit as i64], |r| {
                Ok(KeywordPushLog {
                    id: r.get(0)?,
                    event_key: r.get(1)?,
                    thread_id: r.get(2)?,
                    server_id: r.get(3)?,
                    sender_id: r.get(4)?,
                    matched_keyword: r.get(5)?,
                    channel: r.get(6)?,
                    target: r.get(7)?,
                    body_preview: r.get(8)?,
                    status: r.get(9)?,
                    error: r.get(10)?,
                    created_at: r.get(11)?,
                    updated_at: r.get(12)?,
                })
            })?;
            Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
        })
    }

    // ── Scheduled Summary LLM Config, Rules & Jobs ──────────────────────────

    pub fn load_summary_llm_config(&self, account: &str) -> Result<SummaryLlmConfig> {
        self.control(account, |db| {
            let row = db
                .query_row(
                    "SELECT provider,base_url,model,api_key,updated_at FROM summary_llm_config WHERE singleton=1",
                    [],
                    |r| {
                        Ok(SummaryLlmConfig {
                            provider: r.get(0)?,
                            base_url: r.get(1)?,
                            model: r.get(2)?,
                            api_key: r.get(3)?,
                            updated_at: r.get(4)?,
                        })
                    },
                )
                .optional()?;
            Ok(row.unwrap_or_default())
        })
    }

    pub fn save_summary_llm_config(&self, account: &str, cfg: &SummaryLlmConfig) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            db.execute(
                "INSERT INTO summary_llm_config(singleton,provider,base_url,model,api_key,updated_at) \
                 VALUES(1,?1,?2,?3,?4,?5) \
                 ON CONFLICT(singleton) DO UPDATE SET \
                    provider=excluded.provider, \
                    base_url=excluded.base_url, \
                    model=excluded.model, \
                    api_key=excluded.api_key, \
                    updated_at=excluded.updated_at",
                params![cfg.provider, cfg.base_url, cfg.model, cfg.api_key, now],
            )?;
            Ok(())
        })
    }

    pub fn list_summary_rules(&self, account: &str) -> Result<Vec<ScheduledSummaryRule>> {
        self.control(account, |db| {
            let mut stmt = db.prepare(
                "SELECT id,name,enabled,timezone,schedule,time_hhmm,weekday,hours,window_kind,custom_start,custom_end,auto_send,sources_json,recipients_json,focus,combined,next_at,updated_at \
                 FROM scheduled_summary_rules ORDER BY name ASC, id ASC",
            )?;
            let rows = stmt.query_map([], row_to_summary_rule)?;
            Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
        })
    }

    pub fn get_summary_rule(
        &self,
        account: &str,
        id: &str,
    ) -> Result<Option<ScheduledSummaryRule>> {
        self.control(account, |db| {
            let row = db
                .query_row(
                    "SELECT id,name,enabled,timezone,schedule,time_hhmm,weekday,hours,window_kind,custom_start,custom_end,auto_send,sources_json,recipients_json,focus,combined,next_at,updated_at \
                     FROM scheduled_summary_rules WHERE id=?1",
                    [id],
                    row_to_summary_rule,
                )
                .optional()?;
            Ok(row)
        })
    }

    pub fn upsert_summary_rule(&self, account: &str, rule: &ScheduledSummaryRule) -> Result<()> {
        if rule.id.is_empty() || rule.name.trim().is_empty() {
            bail!("invalid_summary_rule");
        }
        let now = chrono::Utc::now().to_rfc3339();
        let sources_json = serde_json::to_string(&rule.sources)?;
        let recipients_json = serde_json::to_string(&rule.recipients)?;
        self.control(account, |db| {
            db.execute(
                "INSERT INTO scheduled_summary_rules(\
                    id,name,enabled,timezone,schedule,time_hhmm,weekday,hours,window_kind,custom_start,custom_end,auto_send,sources_json,recipients_json,focus,combined,next_at,updated_at\
                ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18) \
                ON CONFLICT(id) DO UPDATE SET \
                    name=excluded.name, \
                    enabled=excluded.enabled, \
                    timezone=excluded.timezone, \
                    schedule=excluded.schedule, \
                    time_hhmm=excluded.time_hhmm, \
                    weekday=excluded.weekday, \
                    hours=excluded.hours, \
                    window_kind=excluded.window_kind, \
                    custom_start=excluded.custom_start, \
                    custom_end=excluded.custom_end, \
                    auto_send=excluded.auto_send, \
                    sources_json=excluded.sources_json, \
                    recipients_json=excluded.recipients_json, \
                    focus=excluded.focus, \
                    combined=excluded.combined, \
                    next_at=excluded.next_at, \
                    updated_at=excluded.updated_at",
                params![
                    rule.id,
                    rule.name.trim(),
                    i64::from(rule.enabled),
                    rule.timezone,
                    rule.schedule,
                    rule.time_hhmm,
                    rule.weekday,
                    rule.hours,
                    rule.window_kind,
                    rule.custom_start,
                    rule.custom_end,
                    i64::from(rule.auto_send),
                    sources_json,
                    recipients_json,
                    rule.focus,
                    i64::from(rule.combined),
                    rule.next_at,
                    now,
                ],
            )?;
            Ok(())
        })
    }

    pub fn delete_summary_rule(&self, account: &str, id: &str) -> Result<bool> {
        self.control(account, |db| {
            let changed = db.execute("DELETE FROM scheduled_summary_rules WHERE id=?1", [id])?;
            Ok(changed > 0)
        })
    }

    pub fn save_summary_job(&self, account: &str, job: &ScheduledSummaryJob) -> Result<()> {
        let now = chrono::Utc::now().to_rfc3339();
        let summary_json = job
            .summary_json
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        self.control(account, |db| {
            let tx = db.transaction()?;
            tx.execute(
                "INSERT INTO scheduled_summary_jobs(\
                    id,rule_id,rule_name,window_start,window_end,state,preview,summary_text,summary_json,message_count,delivery_status,error,created_at,updated_at\
                ) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14) \
                ON CONFLICT(id) DO UPDATE SET \
                    state=excluded.state, \
                    preview=excluded.preview, \
                    summary_text=excluded.summary_text, \
                    summary_json=excluded.summary_json, \
                    message_count=excluded.message_count, \
                    delivery_status=excluded.delivery_status, \
                    error=excluded.error, \
                    updated_at=excluded.updated_at",
                params![
                    job.id,
                    job.rule_id,
                    job.rule_name,
                    job.window_start,
                    job.window_end,
                    job.state,
                    i64::from(job.preview),
                    job.summary_text,
                    summary_json,
                    job.message_count,
                    job.delivery_status,
                    job.error,
                    job.created_at,
                    now,
                ],
            )?;
            const EXCESS: &str = "SELECT id FROM scheduled_summary_jobs ORDER BY created_at DESC, rowid DESC LIMIT -1 OFFSET ?1";
            tx.execute(&format!("DELETE FROM scheduled_summary_deliveries WHERE job_id IN ({EXCESS})"), [MAX_SUMMARY_JOBS])?;
            tx.execute(&format!("DELETE FROM scheduled_summary_jobs WHERE id IN ({EXCESS})"), [MAX_SUMMARY_JOBS])?;
            tx.commit()?;
            Ok(())
        })
    }

    /// Update an existing job without restoring history deleted during a run.
    pub fn update_summary_job(&self, account: &str, job: &ScheduledSummaryJob) -> Result<bool> {
        let now = chrono::Utc::now().to_rfc3339();
        let summary_json = job
            .summary_json
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        self.control(account, |db| {
            Ok(db.execute(
                "UPDATE scheduled_summary_jobs SET state=?2, preview=?3, summary_text=?4,
                 summary_json=?5, message_count=?6, delivery_status=?7, error=?8, updated_at=?9
                 WHERE id=?1",
                params![
                    job.id,
                    job.state,
                    job.preview,
                    job.summary_text,
                    summary_json,
                    job.message_count,
                    job.delivery_status,
                    job.error,
                    now
                ],
            )? != 0)
        })
    }

    pub fn get_summary_job(&self, account: &str, id: &str) -> Result<Option<ScheduledSummaryJob>> {
        self.control(account, |db| {
            let mut job = db
                .query_row(
                    &format!(
                        "SELECT {SUMMARY_JOB_COLUMNS} FROM scheduled_summary_jobs WHERE id=?1"
                    ),
                    [id],
                    row_to_summary_job,
                )
                .optional()?;
            if let Some(job) = job.as_mut() {
                job.deliveries = summary_deliveries_for_jobs(db, &[id])?
                    .remove(id)
                    .unwrap_or_default();
            }
            Ok(job)
        })
    }

    pub fn list_summary_jobs(
        &self,
        account: &str,
        limit: usize,
    ) -> Result<Vec<ScheduledSummaryJob>> {
        self.list_summary_jobs_filtered(
            account,
            &SummaryJobQuery {
                limit: Some(limit),
                ..Default::default()
            },
        )
    }

    /// Record a recipient submission attempt and retain the latest account-local rows.
    #[allow(clippy::too_many_arguments)]
    pub fn record_summary_delivery(
        &self,
        account: &str,
        job_id: &str,
        rule_id: &str,
        rule_name: &str,
        recipient_id: &str,
        status: &str,
        error: Option<&str>,
        is_test: bool,
        sent_at: i64,
    ) -> Result<i64> {
        let now = chrono::Utc::now().to_rfc3339();
        self.control(account, |db| {
            let tx = db.transaction()?;
            let inserted = tx.execute(
                "INSERT INTO scheduled_summary_deliveries(job_id,rule_id,rule_name,recipient_id,status,error,is_test,sent_at,created_at)
                 SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9 WHERE EXISTS(SELECT 1 FROM scheduled_summary_jobs WHERE id=?1)",
                params![job_id, rule_id, rule_name, recipient_id, status, error, is_test, sent_at, now],
            )?;
            ensure!(inserted == 1, "summary_job_not_found");
            let id = tx.last_insert_rowid();
            tx.execute(
                "DELETE FROM scheduled_summary_deliveries WHERE id IN (
                    SELECT id FROM scheduled_summary_deliveries ORDER BY sent_at DESC,id DESC LIMIT -1 OFFSET ?1
                )",
                [MAX_SUMMARY_DELIVERIES],
            )?;
            tx.commit()?;
            Ok(id)
        })
    }

    /// Read retained delivery attempts, newest insertion first for each job.
    pub fn list_summary_deliveries_for_jobs(
        &self,
        account: &str,
        job_ids: &[String],
    ) -> Result<BTreeMap<String, Vec<ScheduledSummaryDelivery>>> {
        self.control(account, |db| summary_deliveries_for_jobs(db, job_ids))
    }

    /// List account-local jobs with optional status, rule and substring filters.
    pub fn list_summary_jobs_filtered(
        &self,
        account: &str,
        query: &SummaryJobQuery,
    ) -> Result<Vec<ScheduledSummaryJob>> {
        let needle = trimmed(query.query.as_deref()).map(str::to_lowercase);
        let status = summary_delivery_filter(query.delivery_status.as_deref())?;
        let limit = query.limit.unwrap_or(30).clamp(1, 200);
        self.control(account, |db| {
            let mut statement = db.prepare(&format!(
                "SELECT {SUMMARY_JOB_COLUMNS} FROM scheduled_summary_jobs {SUMMARY_JOB_FILTER}
                 ORDER BY created_at DESC,rowid DESC LIMIT ?3"
            ))?;
            let mut jobs = statement
                .query_map(
                    params![
                        trimmed(query.rule_id.as_deref()),
                        status,
                        if needle.is_some() {
                            MAX_SUMMARY_JOBS
                        } else {
                            limit as i64
                        }
                    ],
                    row_to_summary_job,
                )?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let ids = jobs.iter().map(|job| job.id.as_str()).collect::<Vec<_>>();
            let mut deliveries = summary_deliveries_for_jobs(db, &ids)?;
            for job in &mut jobs {
                job.deliveries = deliveries.remove(&job.id).unwrap_or_default();
            }
            if let Some(needle) = needle {
                jobs.retain(|job| {
                    let contains = |text: &str| text.to_lowercase().contains(&needle);
                    contains(&job.rule_name)
                        || contains(&job.summary_text)
                        || job.error.as_deref().is_some_and(contains)
                        || job.deliveries.iter().any(|row| contains(&row.recipient_id))
                });
                jobs.truncate(limit);
            }
            Ok(jobs)
        })
    }

    /// Delete one summary job and its delivery attempts atomically.
    pub fn delete_summary_job(&self, account: &str, job_id: &str) -> Result<bool> {
        self.control(account, |db| {
            let tx = db.transaction()?;
            tx.execute(
                "DELETE FROM scheduled_summary_deliveries WHERE job_id=?1",
                [job_id],
            )?;
            let deleted = tx.execute("DELETE FROM scheduled_summary_jobs WHERE id=?1", [job_id])?;
            tx.commit()?;
            Ok(deleted != 0)
        })
    }

    /// Delete summary history matching the supplied rule and delivery status.
    pub fn clear_summary_jobs(
        &self,
        account: &str,
        rule_id: Option<&str>,
        delivery_status: Option<&str>,
    ) -> Result<usize> {
        ensure!(
            ![rule_id, delivery_status]
                .into_iter()
                .flatten()
                .any(|value| value.trim().is_empty()),
            "empty_summary_history_filter"
        );
        let status = summary_delivery_filter(delivery_status)?;
        self.control(account, |db| {
            let tx = db.transaction()?;
            let filters = params![trimmed(rule_id), status];
            tx.execute(
                &format!(
                    "DELETE FROM scheduled_summary_deliveries WHERE job_id IN
                          (SELECT id FROM scheduled_summary_jobs {SUMMARY_JOB_FILTER})"
                ),
                filters,
            )?;
            let count = tx.execute(
                &format!("DELETE FROM scheduled_summary_jobs {SUMMARY_JOB_FILTER}"),
                filters,
            )?;
            tx.commit()?;
            Ok(count)
        })
    }
}

fn trimmed(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}

fn summary_delivery_filter(value: Option<&str>) -> Result<Option<String>> {
    let status = trimmed(value).map(str::to_ascii_lowercase);
    if !matches!(
        status.as_deref(),
        None | Some("none" | "submitted" | "partial" | "failed" | "sent")
    ) {
        bail!("invalid_summary_delivery_status");
    }
    Ok(status)
}

fn summary_deliveries_for_jobs(
    db: &Connection,
    ids: &[impl AsRef<str>],
) -> Result<BTreeMap<String, Vec<ScheduledSummaryDelivery>>> {
    let mut result = BTreeMap::<String, Vec<ScheduledSummaryDelivery>>::new();
    let mut seen = BTreeSet::new();
    let ids = ids
        .iter()
        .map(AsRef::as_ref)
        .filter(|id| seen.insert(*id))
        .collect::<Vec<_>>();
    for ids in ids.chunks(500) {
        let placeholders = vec!["?"; ids.len()].join(",");
        let mut statement = db.prepare(&format!(
            "SELECT id,job_id,rule_id,rule_name,recipient_id,status,error,is_test,sent_at,created_at
             FROM scheduled_summary_deliveries WHERE job_id IN ({placeholders}) ORDER BY id DESC"
        ))?;
        let rows = statement.query_map(params_from_iter(ids.iter()), |row| {
            Ok(ScheduledSummaryDelivery {
                id: row.get(0)?,
                job_id: row.get(1)?,
                rule_id: row.get(2)?,
                rule_name: row.get(3)?,
                recipient_id: row.get(4)?,
                status: row.get(5)?,
                error: row.get(6)?,
                is_test: row.get(7)?,
                sent_at: row.get(8)?,
                created_at: row.get(9)?,
            })
        })?;
        for row in rows {
            let row = row?;
            result.entry(row.job_id.clone()).or_default().push(row);
        }
    }
    Ok(result)
}

fn row_to_summary_rule(r: &rusqlite::Row<'_>) -> rusqlite::Result<ScheduledSummaryRule> {
    let sources_raw: String = r.get(12)?;
    let recipients_raw: String = r.get(13)?;
    Ok(ScheduledSummaryRule {
        id: r.get(0)?,
        name: r.get(1)?,
        enabled: r.get::<_, i64>(2)? != 0,
        timezone: r.get(3)?,
        schedule: r.get(4)?,
        time_hhmm: r.get(5)?,
        weekday: r.get(6)?,
        hours: r.get(7)?,
        window_kind: r.get(8)?,
        custom_start: r.get(9)?,
        custom_end: r.get(10)?,
        auto_send: r.get::<_, i64>(11)? != 0,
        sources: serde_json::from_str(&sources_raw).unwrap_or_default(),
        recipients: serde_json::from_str(&recipients_raw).unwrap_or_default(),
        focus: r.get(14)?,
        combined: r.get::<_, i64>(15)? != 0,
        next_at: r.get(16)?,
        updated_at: r.get(17)?,
    })
}

fn row_to_summary_job(r: &rusqlite::Row<'_>) -> rusqlite::Result<ScheduledSummaryJob> {
    let summary_json_raw: Option<String> = r.get(8)?;
    Ok(ScheduledSummaryJob {
        id: r.get(0)?,
        rule_id: r.get(1)?,
        rule_name: r.get(2)?,
        window_start: r.get(3)?,
        window_end: r.get(4)?,
        state: r.get(5)?,
        preview: r.get::<_, i64>(6)? != 0,
        summary_text: r.get(7)?,
        summary_json: summary_json_raw.and_then(|s| serde_json::from_str(&s).ok()),
        message_count: r.get(9)?,
        delivery_status: r.get(10)?,
        error: r.get(11)?,
        created_at: r.get(12)?,
        updated_at: r.get(13)?,
        deliveries: Vec::new(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> (tempfile::TempDir, Store) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("data")).unwrap();
        store.create_account("test").unwrap();
        (dir, store)
    }

    fn job(id: &str, rule_id: &str, status: &str, time: i64) -> ScheduledSummaryJob {
        ScheduledSummaryJob {
            id: id.into(),
            rule_id: rule_id.into(),
            rule_name: "Daily Équipe".into(),
            window_start: 0,
            window_end: time,
            state: "completed".into(),
            preview: false,
            summary_text: "Résumé 100%".into(),
            summary_json: None,
            message_count: 1,
            delivery_status: status.into(),
            error: Some("Synthetic Error".into()),
            created_at: time,
            updated_at: String::new(),
            deliveries: vec![],
        }
    }

    #[test]
    fn migrates_from_v17_without_losing_jobs() -> Result<()> {
        let (_dir, store) = fixture();
        store.save_summary_job("test", &job("original", "one", "none", 1))?;
        let path = store.account_dir("test")?.join("agent/control.sqlite");
        {
            let db = Connection::open(path)?;
            db.execute_batch("DROP TABLE scheduled_summary_deliveries; PRAGMA user_version=17;")?;
        }
        store.control("test", |db| {
            let version: i64 = db.pragma_query_value(None, "user_version", |row| row.get(0))?;
            assert_eq!(version, 18);
            let indexes: i64 = db.query_row(
                "SELECT count(*) FROM sqlite_schema WHERE type='index' AND tbl_name='scheduled_summary_deliveries'",
                [], |row| row.get(0),
            )?;
            assert_eq!(indexes, 2);
            Ok(())
        })?;
        assert!(store
            .get_summary_job("test", "original")?
            .unwrap()
            .deliveries
            .is_empty());
        Ok(())
    }

    #[test]
    fn delivery_history_retains_the_latest_attempts() -> Result<()> {
        let (_dir, store) = fixture();
        store.save_summary_job("test", &job("job", "one", "none", 1))?;
        store.control("test", |db| {
            db.execute(
                "WITH RECURSIVE sequence(n) AS (
                    SELECT 1 UNION ALL SELECT n+1 FROM sequence WHERE n<?1
                 )
                 INSERT INTO scheduled_summary_deliveries(job_id,rule_id,rule_name,recipient_id,status,sent_at,created_at)
                 SELECT 'job','one','Daily','recipient','submitted',n,'' FROM sequence",
                [MAX_SUMMARY_DELIVERIES],
            )?;
            Ok(())
        })?;
        let latest = store.record_summary_delivery(
            "test",
            "job",
            "one",
            "Daily",
            "recipient",
            "submitted",
            None,
            false,
            MAX_SUMMARY_DELIVERIES + 1,
        )?;
        let deliveries = store.get_summary_job("test", "job")?.unwrap().deliveries;
        assert_eq!(deliveries.len() as i64, MAX_SUMMARY_DELIVERIES);
        assert_eq!(deliveries.first().unwrap().id, latest);
        assert_eq!(deliveries.last().unwrap().sent_at, 2);
        Ok(())
    }

    #[test]
    fn delivery_history_filters_and_deletes_with_jobs() -> Result<()> {
        let (_dir, store) = fixture();
        for j in [
            job("old", "one", "submitted", 1),
            job("partial", "one", "partial", 2),
            job("pending", "one", "none", 3),
            job("failed", "two", "failed", 4),
        ] {
            store.save_summary_job("test", &j)?;
        }
        let first = store.record_summary_delivery(
            "test",
            "old",
            "one",
            "Daily Équipe",
            "Peer_ÁBC",
            "submitted",
            None,
            false,
            10,
        )?;
        let retry = store.record_summary_delivery(
            "test",
            "old",
            "one",
            "Daily Équipe",
            "Peer_ÁBC",
            "failed",
            Some("rejected"),
            true,
            11,
        )?;
        store.record_summary_delivery(
            "test",
            "partial",
            "one",
            "Daily Équipe",
            "someone_else",
            "submitted",
            None,
            false,
            12,
        )?;
        let loaded = store.get_summary_job("test", "old")?.unwrap();
        assert_eq!(
            loaded
                .deliveries
                .iter()
                .map(|row| row.id)
                .collect::<Vec<_>>(),
            [retry, first]
        );
        assert!(loaded.deliveries[0].is_test);
        assert_eq!(loaded.deliveries[0].error.as_deref(), Some("rejected"));
        assert_eq!(store.list_summary_jobs("test", 10)?[2].deliveries.len(), 1);

        let mut filter = SummaryJobQuery {
            rule_id: Some("one".into()),
            delivery_status: Some("SENT".into()),
            query: Some("peer_ábc".into()),
            limit: Some(1),
        };
        let result = store.list_summary_jobs_filtered("test", &filter)?;
        assert_eq!(result[0].id, "old");
        assert_eq!(result[0].deliveries.len(), 2);
        for term in ["ÉQUIPE", "résumé 100%", "SYNTHETIC ERROR"] {
            filter.query = Some(term.into());
            assert_eq!(
                store.list_summary_jobs_filtered("test", &filter)?[0].id,
                "partial"
            );
        }
        assert!(store.delete_summary_job("test", "old")?);
        assert!(!store.delete_summary_job("test", "old")?);
        assert_eq!(
            store.clear_summary_jobs("test", Some("one"), Some("sent"))?,
            1
        );
        assert!(store
            .list_summary_deliveries_for_jobs("test", &["old".into(), "partial".into()])?
            .is_empty());
        assert_eq!(store.list_summary_jobs("test", 10)?.len(), 2);
        assert!(store
            .clear_summary_jobs("test", None, Some("unknown"))
            .is_err());
        assert_eq!(store.clear_summary_jobs("test", None, None)?, 2);
        assert!(!store.update_summary_job("test", &loaded)?);
        Ok(())
    }
}
