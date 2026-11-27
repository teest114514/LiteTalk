//! Real-time keyword message push engine and scheduled LLM chat summary engine
//! (modeled after `chatlog_alpha-private`'s `messagehook`, `chatsummary`, and `scheduledsummary`).
use crate::Core;
use anyhow::{bail, ensure, Context, Result};
use chrono::{Datelike, NaiveTime, TimeZone, Utc};
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    process::{Command, Stdio},
    sync::Arc,
    time::{Duration, Instant},
};
use wechat_store::{KeywordPushConfig, ScheduledSummaryJob, ScheduledSummaryRule};

/// Split comma / Chinese-comma / semicolon / pipe / newline separated lists cleanly.
pub fn split_rule_items(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    for part in raw.split(|c| matches!(c, ',' | '，' | ';' | '；' | '|' | '\n' | '\r')) {
        let trimmed = part.trim();
        if !trimmed.is_empty() && !out.iter().any(|existing| existing == trimmed) {
            out.push(trimmed.to_owned());
        }
    }
    out
}

/// Evaluate whether an incoming message matches a `KeywordPushConfig`.
/// Returns `Some(matched_reason)` if it should trigger a push, `None` otherwise.
pub fn evaluate_keyword_push_match(
    cfg: &KeywordPushConfig,
    thread_id: &str,
    body: &str,
    created_at: i64,
    is_self: bool,
) -> Option<String> {
    if cfg.paused || is_self {
        return None;
    }
    if cfg.effective_at > 0 && created_at > 0 && created_at < cfg.effective_at {
        return None;
    }
    if cfg.forward_all {
        return Some("forward_all".to_owned());
    }
    let contacts = split_rule_items(&cfg.forward_contacts);
    if !thread_id.ends_with("@chatroom") && contacts.iter().any(|c| c == thread_id) {
        return Some(format!("contact:{thread_id}"));
    }
    let rooms = split_rule_items(&cfg.forward_chatrooms);
    if thread_id.ends_with("@chatroom") && rooms.iter().any(|r| r == thread_id) {
        return Some(format!("chatroom:{thread_id}"));
    }
    let keywords = split_rule_items(&cfg.keywords);
    if !keywords.is_empty() && !body.trim().is_empty() {
        let lower_body = body.to_lowercase();
        for kw in keywords {
            if lower_body.contains(&kw.to_lowercase()) {
                return Some(kw);
            }
        }
    }
    None
}

fn parse_notify_modes(raw: &str) -> (bool, bool) {
    let mut native = false;
    let mut post = false;
    for tok in raw.split(',') {
        match tok.trim().to_ascii_lowercase().as_str() {
            "native_wechat" | "native_text" | "native_image" | "native_voice" => native = true,
            "post" | "webhook" => post = true,
            _ => {}
        }
    }
    (native, post)
}

fn post_webhook_json(url: &str, idempotency_key: &str, payload: &Value) -> Result<()> {
    let trimmed = url.trim();
    ensure!(
        trimmed.starts_with("https://") || trimmed.starts_with("http://"),
        "invalid_webhook_url"
    );
    let body = serde_json::to_vec(payload)?;
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "-fsS",
            "-X",
            "POST",
            "-H",
            "Content-Type: application/json",
            "-H",
            &format!("Idempotency-Key: {idempotency_key}"),
            "--max-time",
            "15",
            "--data-binary",
            "@-",
            "--",
            trimmed,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("failed to spawn curl for webhook")?;
    if let Some(mut stdin) = child.stdin.take() {
        use std::io::Write;
        stdin.write_all(&body)?;
    }
    let out = child.wait_with_output()?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        bail!("webhook_http_failed: {}", stderr.trim());
    }
    Ok(())
}

impl Core {
    /// Evaluate an incoming message against the account's keyword push config and dispatch
    /// notifications to configured channels (`native_wechat` and/or `post` webhook).
    #[allow(clippy::too_many_arguments)]
    pub fn trigger_keyword_push_async(
        self: &Arc<Self>,
        account: &str,
        thread_id: &str,
        server_id: &str,
        sender_id: Option<&str>,
        body: &str,
        created_at: i64,
        is_self: bool,
    ) {
        let Ok(cfg) = self.store.load_keyword_push_config(account) else {
            return;
        };
        let Some(matched) = evaluate_keyword_push_match(&cfg, thread_id, body, created_at, is_self)
        else {
            return;
        };
        let (use_native, use_post) = parse_notify_modes(&cfg.notify_mode);
        if !use_native && !use_post {
            return;
        }
        let core = self.clone();
        let account = account.to_owned();
        let thread_id = thread_id.to_owned();
        let server_id = server_id.to_owned();
        let sender_id = sender_id.map(str::to_owned);
        let body = body.to_owned();
        tokio::spawn(async move {
            let preview: String = body.chars().take(240).collect();
            let ts = if created_at > 0 {
                created_at
            } else {
                wechat_store::unix_seconds()
            };

            if use_post && !cfg.post_url.trim().is_empty() {
                let target = cfg.post_url.trim().to_owned();
                let event_key = format!("kw:{thread_id}:{server_id}:post:{target}");
                if let Ok(Some(log_id)) = core.store.claim_keyword_push_event(
                    &account,
                    &event_key,
                    &thread_id,
                    &server_id,
                    sender_id.as_deref(),
                    &matched,
                    "post",
                    &target,
                    &preview,
                    ts,
                ) {
                    let payload = json!({
                        "eventKey": event_key,
                        "accountId": account,
                        "threadId": thread_id,
                        "serverId": server_id,
                        "senderId": sender_id,
                        "matchedRule": matched,
                        "body": body,
                        "createdAt": ts,
                    });
                    let url = target.clone();
                    let idem = event_key.clone();
                    let res = tokio::task::spawn_blocking(move || {
                        post_webhook_json(&url, &idem, &payload)
                    })
                    .await;
                    match res {
                        Ok(Ok(())) => {
                            let _ = core.store.update_keyword_push_log(
                                &account,
                                log_id,
                                "delivered",
                                None,
                            );
                        }
                        Ok(Err(e)) => {
                            let _ = core.store.update_keyword_push_log(
                                &account,
                                log_id,
                                "failed",
                                Some(&e.to_string()),
                            );
                        }
                        Err(_) => {
                            let _ = core.store.update_keyword_push_log(
                                &account,
                                log_id,
                                "failed",
                                Some("worker_failed"),
                            );
                        }
                    }
                }
            }

            if use_native {
                let targets = split_rule_items(&cfg.native_targets);
                for target in targets {
                    // Never forward back into the same source thread (prevents loops).
                    if target == thread_id {
                        continue;
                    }
                    let event_key = format!("kw:{thread_id}:{server_id}:native:{target}");
                    let Ok(Some(log_id)) = core.store.claim_keyword_push_event(
                        &account,
                        &event_key,
                        &thread_id,
                        &server_id,
                        sender_id.as_deref(),
                        &matched,
                        "native_wechat",
                        &target,
                        &preview,
                        ts,
                    ) else {
                        continue;
                    };
                    let text = format!(
                        "[关键词推送 | 命中: {matched}]\n来源会话: {thread_id}\n发送者: {}\n内容: {preview}",
                        sender_id.as_deref().unwrap_or(thread_id.as_str())
                    );
                    let idem_key = format!("kwpush-{log_id}-{server_id}");
                    match core.send_text(&account, &idem_key, &target, &text).await {
                        Ok(_) => {
                            let _ = core.store.update_keyword_push_log(
                                &account,
                                log_id,
                                "submitted",
                                None,
                            );
                        }
                        Err(e) => {
                            let _ = core.store.update_keyword_push_log(
                                &account,
                                log_id,
                                "failed",
                                Some(&e.to_string()),
                            );
                        }
                    }
                }
            }
        });
    }

    /// Send a one-off test notification to verify webhook and/or native WeChat target connectivity.
    pub async fn test_keyword_push(self: &Arc<Self>, account: &str) -> Result<Value> {
        let cfg = self.store.load_keyword_push_config(account)?;
        let (use_native, use_post) = parse_notify_modes(&cfg.notify_mode);
        let mut results = Vec::new();
        let now = wechat_store::unix_seconds();

        if use_post && !cfg.post_url.trim().is_empty() {
            let url = cfg.post_url.trim().to_owned();
            let idem = format!("kwtest-{account}-{now}");
            let payload = json!({
                "eventKey": idem,
                "test": true,
                "accountId": account,
                "matchedRule": "test",
                "body": "agent-wechat 关键词推送测试消息",
                "createdAt": now,
            });
            let u2 = url.clone();
            let i2 = idem.clone();
            let outcome =
                tokio::task::spawn_blocking(move || post_webhook_json(&u2, &i2, &payload))
                    .await
                    .map_err(|_| anyhow::anyhow!("worker_failed"))?;
            results.push(json!({
                "channel": "post",
                "target": url,
                "ok": outcome.is_ok(),
                "error": outcome.err().map(|e| e.to_string()),
            }));
        }

        if use_native {
            for target in split_rule_items(&cfg.native_targets) {
                let idem = format!("kwtest-{account}-{now}-{target}");
                let res = self
                    .send_text(
                        account,
                        &idem,
                        &target,
                        "[关键词推送测试] agent-wechat 关键词消息推送通道连通正常。",
                    )
                    .await;
                results.push(json!({
                    "channel": "native_wechat",
                    "target": target,
                    "ok": res.is_ok(),
                    "error": res.err().map(|e| e.to_string()),
                }));
            }
        }
        Ok(json!({ "results": results }))
    }

    // ── Scheduled Chat Summary Engine ───────────────────────────────────────

    /// Compute the next scheduled Unix timestamp (seconds) after `now_ts` for a rule.
    pub fn compute_next_summary_at(rule: &ScheduledSummaryRule, now_ts: i64) -> i64 {
        let tz_offset_secs = parse_timezone_offset_secs(&rule.timezone);
        let fixed = chrono::FixedOffset::east_opt(tz_offset_secs)
            .unwrap_or_else(|| chrono::FixedOffset::east_opt(8 * 3600).unwrap());
        let now_utc = Utc
            .timestamp_opt(now_ts, 0)
            .single()
            .unwrap_or_else(Utc::now);
        if rule.schedule == "interval" {
            let hours = rule.hours.clamp(1, 168) as i64;
            return now_ts + hours * 3600;
        }
        let target_time = NaiveTime::parse_from_str(&rule.time_hhmm, "%H:%M")
            .unwrap_or_else(|_| NaiveTime::from_hms_opt(21, 0, 0).unwrap());
        let local_now = now_utc.with_timezone(&fixed);
        for d in 0..=8 {
            let date = local_now.date_naive() + chrono::Duration::days(d);
            if let Some(dt) = date
                .and_time(target_time)
                .and_local_timezone(fixed)
                .single()
            {
                let ts = dt.timestamp();
                if ts > now_ts {
                    if rule.schedule == "weekly" {
                        let wd = dt.weekday().num_days_from_sunday() as i32;
                        if wd != rule.weekday.clamp(0, 6) {
                            continue;
                        }
                    }
                    return ts;
                }
            }
        }
        now_ts + 24 * 3600
    }

    /// Compute `[window_start, window_end)` in Unix seconds for a summary run at `now_ts`.
    pub fn compute_summary_window(rule: &ScheduledSummaryRule, now_ts: i64) -> (i64, i64) {
        let tz_offset_secs = parse_timezone_offset_secs(&rule.timezone);
        let fixed = chrono::FixedOffset::east_opt(tz_offset_secs)
            .unwrap_or_else(|| chrono::FixedOffset::east_opt(8 * 3600).unwrap());
        let now_utc = Utc
            .timestamp_opt(now_ts, 0)
            .single()
            .unwrap_or_else(Utc::now);
        let local_now = now_utc.with_timezone(&fixed);
        match rule.window_kind.as_str() {
            "today" => {
                let start = local_now
                    .date_naive()
                    .and_hms_opt(0, 0, 0)
                    .and_then(|dt| dt.and_local_timezone(fixed).single())
                    .map(|dt| dt.timestamp())
                    .unwrap_or(now_ts - 24 * 3600);
                (start, now_ts)
            }
            "custom" => {
                let parse_dt = |raw: Option<&str>| -> Option<i64> {
                    let s = raw?.trim();
                    if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
                        return Some(dt.timestamp());
                    }
                    chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M")
                        .ok()
                        .and_then(|ndt| ndt.and_local_timezone(fixed).single())
                        .map(|dt| dt.timestamp())
                };
                let start = parse_dt(rule.custom_start.as_deref()).unwrap_or(now_ts - 24 * 3600);
                let end = parse_dt(rule.custom_end.as_deref()).unwrap_or(now_ts);
                if end > start {
                    (start, end)
                } else {
                    (now_ts - 24 * 3600, now_ts)
                }
            }
            _ => {
                // `previous_cycle`
                let span = match rule.schedule.as_str() {
                    "weekly" => 7 * 24 * 3600,
                    "interval" => rule.hours.clamp(1, 168) as i64 * 3600,
                    _ => 24 * 3600,
                };
                (now_ts - span, now_ts)
            }
        }
    }

    /// Probe a configured OpenAI-compatible LLM without sending chat history.
    pub async fn test_summary_llm(
        &self,
        account: &str,
        base_url_override: Option<&str>,
        model_override: Option<&str>,
        api_key_override: Option<&str>,
    ) -> Result<Value> {
        self.store.account(account)?;
        let start = Instant::now();
        let failure = |endpoint: &str, model: &str, error: &str| {
            json!({
                "ok": false, "latencyMs": start.elapsed().as_millis(), "endpoint": endpoint,
                "model": model, "error": error,
            })
        };
        let Ok(mut llm) = self.store.load_summary_llm_config(account) else {
            return Ok(failure("", "", "summary_llm_config_unavailable"));
        };
        for (field, input) in [
            (&mut llm.base_url, base_url_override),
            (&mut llm.model, model_override),
            (&mut llm.api_key, api_key_override),
        ] {
            if let Some(value) = input.map(str::trim).filter(|s| !s.is_empty()) {
                *field = value.to_owned();
            }
        }
        let model = summary_llm_model(&llm.model).to_owned();
        let endpoint = match summary_llm_endpoint(&llm.base_url) {
            Ok(endpoint) => endpoint,
            Err(error) => return Ok(failure("", &model, &error.to_string())),
        };
        let (target, probe_model) = (endpoint.clone(), model.clone());
        let result = tokio::task::spawn_blocking(move || {
            let request = json!({
                "model": probe_model, "messages": [{"role": "user", "content": "请仅回复OK"}],
                "max_tokens": 16, "stream": false,
            });
            let content = request_llm_content(&target, &llm.api_key, &request, "25")?;
            Ok::<_, anyhow::Error>(
                content
                    .replace(llm.api_key.trim(), "[redacted]")
                    .chars()
                    .take(120)
                    .collect::<String>(),
            )
        })
        .await;
        Ok(match result {
            Ok(Ok(reply)) => json!({
                "ok": true, "latencyMs": start.elapsed().as_millis(), "endpoint": endpoint,
                "model": model, "replyPreview": reply,
            }),
            Ok(Err(error)) => failure(&endpoint, &model, &error.to_string()),
            Err(_) => failure(&endpoint, &model, "worker_failed"),
        })
    }

    /// Execute one scheduled summary job for `rule_id`.
    /// When `send_now` is `true`, delivers the generated summary to `rule.recipients`.
    pub async fn run_scheduled_summary_job(
        self: &Arc<Self>,
        account: &str,
        rule_id: &str,
        preview: bool,
        send_now: bool,
    ) -> Result<ScheduledSummaryJob> {
        self.run_scheduled_summary_job_with_options(
            account, rule_id, preview, send_now, None, false,
        )
        .await
    }

    /// Generate a summary, optionally submitting it to override or configured recipients.
    pub async fn run_scheduled_summary_job_with_options(
        self: &Arc<Self>,
        account: &str,
        rule_id: &str,
        preview: bool,
        send_now: bool,
        override_recipients: Option<Vec<String>>,
        is_test: bool,
    ) -> Result<ScheduledSummaryJob> {
        let rule = self
            .store
            .get_summary_rule(account, rule_id)?
            .context("summary_rule_not_found")?;
        let llm = self.store.load_summary_llm_config(account)?;
        ensure!(
            (send_now && is_test) || !llm.api_key.trim().is_empty(),
            "missing_llm_api_key"
        );
        ensure!(!rule.sources.is_empty(), "summary_sources_empty");

        let now = wechat_store::unix_seconds();
        let (window_start, window_end) = Self::compute_summary_window(&rule, now);
        let job_id = format!("sum_{}", uuid::Uuid::new_v4().simple());
        let mut job = ScheduledSummaryJob {
            id: job_id.clone(),
            rule_id: rule.id.clone(),
            rule_name: rule.name.clone(),
            window_start,
            window_end,
            state: "running".into(),
            preview,
            summary_text: String::new(),
            summary_json: None,
            message_count: 0,
            delivery_status: "none".into(),
            error: None,
            created_at: now,
            updated_at: chrono::Utc::now().to_rfc3339(),
            deliveries: Vec::new(),
        };
        self.store.save_summary_job(account, &job)?;

        // Collect messages from each configured source thread in [window_start, window_end).
        let core_clone = self.clone();
        let acc_clone = account.to_owned();
        let sources = rule.sources.clone();
        let collected = tokio::task::spawn_blocking(move || -> Result<Vec<Value>> {
            collect_summary_messages(&core_clone, &acc_clone, &sources, window_start, window_end)
        })
        .await
        .map_err(|_| anyhow::anyhow!("worker_failed"))?;

        let lines = match collected {
            Ok(v) => v,
            Err(e) => {
                job.state = "failed".into();
                job.error = Some(e.to_string());
                self.store.update_summary_job(account, &job)?;
                return Ok(job);
            }
        };
        job.message_count = lines.len() as i64;

        if lines.is_empty() {
            job.state = "completed".into();
            job.summary_text = format!("【{}】本周期内暂无新消息。", rule.name);
        } else {
            let focus = rule.focus.clone();
            let rule_name = rule.name.clone();
            let llm_res = tokio::task::spawn_blocking(move || {
                call_openai_compat_summary(&llm, &rule_name, &focus, &lines)
            })
            .await
            .map_err(|_| anyhow::anyhow!("worker_failed"))?;
            match llm_res {
                Ok((text, parsed_json)) => {
                    job.state = "completed".into();
                    job.summary_text = text;
                    job.summary_json = parsed_json;
                }
                Err(e) => {
                    job.state = "failed".into();
                    job.error = Some(e.to_string());
                }
            }
        }
        ensure!(
            self.store.update_summary_job(account, &job)?,
            "summary_job_not_found"
        );

        let has_override = override_recipients
            .as_ref()
            .is_some_and(|items| !items.is_empty());
        if job.state == "completed"
            && send_now
            && (is_test
                || (job.message_count != 0 && (has_override || !rule.recipients.is_empty())))
        {
            return self
                .send_summary_job_to_recipients_with_options(
                    account,
                    &job.id,
                    override_recipients,
                    is_test,
                )
                .await;
        }
        self.store
            .get_summary_job(account, &job.id)?
            .context("summary_job_not_found")
    }

    /// Deliver a completed summary job to its rule's configured recipients.
    pub async fn send_summary_job_to_recipients(
        self: &Arc<Self>,
        account: &str,
        job_id: &str,
    ) -> Result<ScheduledSummaryJob> {
        self.send_summary_job_to_recipients_with_options(account, job_id, None, false)
            .await
    }

    /// Submit a new, explicitly requested attempt and record each recipient outcome.
    pub async fn send_summary_job_to_recipients_with_options(
        self: &Arc<Self>,
        account: &str,
        job_id: &str,
        override_recipients: Option<Vec<String>>,
        is_test: bool,
    ) -> Result<ScheduledSummaryJob> {
        let _guard = self.lock_operation(account, "summary_delivery").await?;
        let mut job = self
            .store
            .get_summary_job(account, job_id)?
            .context("summary_job_not_found")?;
        ensure!(job.state == "completed", "summary_job_not_completed");
        let recipients = match override_recipients.filter(|items| !items.is_empty()) {
            Some(items) => items,
            None => {
                self.store
                    .get_summary_rule(account, &job.rule_id)?
                    .context("summary_rule_not_found")?
                    .recipients
            }
        };
        let recipients = validated_summary_recipients(&recipients)?;
        let attempt = uuid::Uuid::new_v4().simple();
        let mut errors = Vec::new();
        for (index, recipient) in recipients.iter().enumerate() {
            ensure!(
                self.store.get_summary_job(account, job_id)?.is_some(),
                "summary_job_not_found"
            );
            let idem = format!("sumjob-{}-{attempt}-{index}", job.id);
            let result = self
                .send_text(account, &idem, recipient, &job.summary_text)
                .await;
            let error = result.err().map(|e| e.to_string());
            self.store.record_summary_delivery(
                account,
                &job.id,
                &job.rule_id,
                &job.rule_name,
                recipient,
                if error.is_some() {
                    "failed"
                } else {
                    "submitted"
                },
                error.as_deref(),
                is_test,
                wechat_store::unix_seconds(),
            )?;
            if let Some(error) = error {
                errors.push(format!("{recipient}: {error}"));
            }
        }
        job.delivery_status = match errors.len() {
            0 => "submitted",
            failed if failed == recipients.len() => "failed",
            _ => "partial",
        }
        .into();
        job.error = (!errors.is_empty()).then(|| errors.join("; "));
        ensure!(
            self.store.update_summary_job(account, &job)?,
            "summary_job_not_found"
        );
        self.store
            .get_summary_job(account, &job.id)?
            .context("summary_job_not_found")
    }

    /// Background watcher that consumes newly committed incoming messages (`message.committed` events)
    /// and triggers keyword push rules in real time without replaying historical messages.
    pub(crate) fn spawn_keyword_push_worker(self: &Arc<Self>) {
        let core = self.clone();
        let notify = Arc::new(tokio::sync::Notify::new());
        let subscription = core.store.subscribe_control_changes(Arc::new({
            let notify = notify.clone();
            move |_| notify.notify_one()
        }));
        tokio::spawn(async move {
            let _sub = subscription;
            let mut cursors: std::collections::BTreeMap<String, i64> =
                std::collections::BTreeMap::new();
            let mut last_epochs = std::collections::BTreeMap::new();
            loop {
                if core.stopping.load(std::sync::atomic::Ordering::Acquire) {
                    break;
                }
                let notified = notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                let mut has_more = false;
                if let Ok(accounts) = core.store.accounts() {
                    for acc in accounts {
                        let epoch = core.store.control_epoch(&acc.id);
                        let cursor = match cursors.get(&acc.id).copied() {
                            Some(c) => c,
                            None => {
                                let Ok(events) = core.store.newest_events(&acc.id, 1) else {
                                    continue;
                                };
                                let latest = events
                                    .last()
                                    .and_then(|e| e.cursor.parse::<i64>().ok())
                                    .unwrap_or(0);
                                cursors.insert(acc.id.clone(), latest);
                                last_epochs.insert(acc.id.clone(), epoch);
                                continue;
                            }
                        };
                        if last_epochs.get(&acc.id) == Some(&epoch) {
                            continue;
                        }
                        let Ok(events) = core.store.events(&acc.id, cursor, 100) else {
                            continue;
                        };
                        let page_full = events.len() == 100;
                        let mut next_cursor = cursor;
                        for ev in events {
                            if let Ok(seq) = ev.cursor.parse::<i64>() {
                                if seq > next_cursor {
                                    next_cursor = seq;
                                }
                            }
                            if ev.kind != "message.committed" {
                                continue;
                            }
                            if ev.data["direction"].as_str() == Some("outgoing") {
                                continue;
                            }
                            let Some(msg_id) = ev.data["messageId"].as_str() else {
                                continue;
                            };
                            let core_read = core.clone();
                            let acc_id = acc.id.clone();
                            let mid = msg_id.to_owned();
                            let msg_opt = tokio::task::spawn_blocking(move || {
                                core_read.message(&acc_id, &mid).ok()
                            })
                            .await
                            .ok()
                            .flatten();
                            if let Some(msg) = msg_opt {
                                let thread_id = msg["threadId"].as_str().unwrap_or("");
                                let server_id = msg["serverId"].as_str().unwrap_or(msg_id);
                                let sender_id = msg["senderId"].as_str();
                                let body = msg["body"].as_str().unwrap_or("");
                                let is_self = msg["direction"].as_str() == Some("outgoing");
                                let created_at = msg["createdAt"]
                                    .as_str()
                                    .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                                    .map(|dt| dt.timestamp())
                                    .unwrap_or_else(wechat_store::unix_seconds);
                                if !thread_id.is_empty() && !body.is_empty() {
                                    core.trigger_keyword_push_async(
                                        &acc.id, thread_id, server_id, sender_id, body, created_at,
                                        is_self,
                                    );
                                }
                            }
                        }
                        cursors.insert(acc.id.clone(), next_cursor);
                        if page_full {
                            // This epoch may contain more than one page.
                            has_more = true;
                        } else {
                            last_epochs.insert(acc.id, epoch);
                        }
                    }
                }
                if !has_more {
                    let _ = tokio::time::timeout(Duration::from_secs(15), notified).await;
                }
            }
        });
    }

    /// Background scheduler tick loop for enabled scheduled summary rules across all accounts.
    pub(crate) fn spawn_scheduled_summary_worker(self: &Arc<Self>) {
        let core = self.clone();
        tokio::spawn(async move {
            loop {
                if core.stopping.load(std::sync::atomic::Ordering::Acquire) {
                    break;
                }
                tokio::time::sleep(Duration::from_secs(30)).await;
                if core.stopping.load(std::sync::atomic::Ordering::Acquire) {
                    break;
                }
                let Ok(accounts) = core.store.accounts() else {
                    continue;
                };
                let now = wechat_store::unix_seconds();
                for acc in accounts {
                    let Ok(rules) = core.store.list_summary_rules(&acc.id) else {
                        continue;
                    };
                    for mut rule in rules {
                        if !rule.enabled {
                            continue;
                        }
                        if rule.next_at <= 0 {
                            rule.next_at = Self::compute_next_summary_at(&rule, now);
                            let _ = core.store.upsert_summary_rule(&acc.id, &rule);
                            continue;
                        }
                        if rule.next_at <= now {
                            rule.next_at = Self::compute_next_summary_at(&rule, now);
                            let _ = core.store.upsert_summary_rule(&acc.id, &rule);
                            let send_now = rule.auto_send;
                            let preview = !send_now;
                            let _ = core
                                .run_scheduled_summary_job(&acc.id, &rule.id, preview, send_now)
                                .await;
                        }
                    }
                }
            }
        });
    }
}

fn collect_summary_messages(
    core: &Core,
    account: &str,
    sources: &[String],
    window_start: i64,
    window_end: i64,
) -> Result<Vec<Value>> {
    use wechat_wcdb_sync::WcdbSyncStore;
    let mirror = WcdbSyncStore::exists_for_account(&core.store.root, account)
        .then(|| WcdbSyncStore::open_for_account(&core.store.root, account))
        .transpose()?;
    let reader = match core.profile_reader(account) {
        Ok(reader) => Some(reader),
        Err(err) if mirror.is_some() && err.to_string() == "profile_keys_missing" => None,
        Err(err) => return Err(err),
    };
    let own = core.profile_username(account)?;
    let mut lines = Vec::new();
    let mut seen = BTreeSet::new();
    for thread_id in sources.iter().collect::<BTreeSet<_>>() {
        if let Some(reader) = &reader {
            let mut query = wechat_profile::MessageQuery {
                chat: Some(thread_id.clone()),
                own_username: own.clone(),
                limit: Some(200),
                ..Default::default()
            };
            let mut in_window = 0;
            'pages: loop {
                let page = reader.messages(&query)?;
                for msg in page.items {
                    if msg.create_time < window_start {
                        break 'pages;
                    }
                    if msg.create_time >= window_end {
                        continue;
                    }
                    if let Some(id) = msg.server_message_id.as_deref() {
                        if !seen.insert((thread_id.clone(), id.to_owned())) {
                            continue;
                        }
                    }
                    let time = msg.create_time;
                    in_window += 1;
                    let norm = crate::profile::normalized_message(
                        account,
                        msg,
                        own.as_deref(),
                        reader.generation(),
                    )?;
                    let body = norm["body"].as_str().unwrap_or("").trim();
                    if !body.is_empty() {
                        lines.push((
                            time,
                            json!({
                                "thread": thread_id,
                                "time": norm["createdAt"],
                                "speaker": if norm["direction"].as_str() == Some("outgoing") {
                                    "本人"
                                } else {
                                    norm["senderId"].as_str().unwrap_or(thread_id)
                                },
                                "text": body.chars().take(1200).collect::<String>(),
                            }),
                        ));
                    }
                    if in_window == 200 {
                        break 'pages;
                    }
                }
                query.cursor = page.next_cursor;
                if query.cursor.is_none() {
                    break;
                }
            }
        }

        if let Some(mirror) = &mirror {
            for msg in mirror.native_messages_in_window(thread_id, window_start, window_end, 200)? {
                let Some(body) = msg.body.as_deref().map(str::trim).filter(|s| !s.is_empty())
                else {
                    continue;
                };
                if msg.is_recalled || !seen.insert((thread_id.clone(), msg.server_id)) {
                    continue;
                }
                let sender = msg.sender_id.as_deref().filter(|s| !s.is_empty());
                lines.push((msg.created_at, json!({
                    "thread": thread_id,
                    "time": chrono::DateTime::from_timestamp(msg.created_at, 0).map(|t| t.to_rfc3339()),
                    "speaker": if own.as_deref().is_some_and(|own| sender == Some(own)) {
                        "本人"
                    } else {
                        sender.unwrap_or(thread_id)
                    },
                    "text": body.chars().take(1200).collect::<String>(),
                })));
            }
        }
    }
    lines.sort_by_key(|(ts, _)| *ts);
    Ok(lines.into_iter().map(|(_, line)| line).collect())
}

fn validated_summary_recipients(input: &[String]) -> Result<Vec<&str>> {
    let mut seen = std::collections::BTreeSet::new();
    let mut recipients = Vec::new();
    for value in input {
        let recipient = value.trim();
        ensure!(
            !recipient.is_empty()
                && recipient.len() <= 256
                && !recipient
                    .chars()
                    .any(|c| c.is_control() || c.is_whitespace()),
            "invalid_summary_recipient"
        );
        if seen.insert(recipient) {
            recipients.push(recipient);
        }
    }
    ensure!(!recipients.is_empty(), "summary_recipients_empty");
    ensure!(recipients.len() <= 200, "too_many_summary_recipients");
    Ok(recipients)
}

fn parse_timezone_offset_secs(tz: &str) -> i32 {
    match tz.trim() {
        "Asia/Shanghai" | "Asia/Singapore" | "Asia/Taipei" | "Asia/Hong_Kong" | "UTC+8" => 8 * 3600,
        "Asia/Tokyo" | "Asia/Seoul" | "UTC+9" => 9 * 3600,
        "UTC" | "Etc/UTC" => 0,
        "America/Los_Angeles" | "UTC-8" => -8 * 3600,
        "America/New_York" | "UTC-5" => -5 * 3600,
        other => {
            if let Some(rest) = other.strip_prefix("UTC+") {
                rest.parse::<i32>().unwrap_or(8) * 3600
            } else if let Some(rest) = other.strip_prefix("UTC-") {
                -rest.parse::<i32>().unwrap_or(0) * 3600
            } else {
                8 * 3600
            }
        }
    }
}

fn summary_llm_endpoint(base: &str) -> Result<String> {
    let base = base.trim();
    let rest = base
        .strip_prefix("https://")
        .or_else(|| base.strip_prefix("http://"))
        .context("invalid_llm_base_url")?;
    let authority = rest.split('/').next().unwrap_or_default();
    ensure!(
        !authority.is_empty()
            && !authority.contains('@')
            && !rest.contains(['?', '#', '\\'])
            && !rest.chars().any(|c| c.is_control() || c.is_whitespace()),
        "invalid_llm_base_url"
    );
    let base = base.trim_end_matches('/');
    Ok(if base.ends_with("/chat/completions") {
        base.to_owned()
    } else {
        format!("{base}/chat/completions")
    })
}

fn summary_llm_model(model: &str) -> &str {
    let model = model.trim();
    if model.is_empty() {
        "deepseek-chat"
    } else {
        model
    }
}

fn request_llm_content(
    endpoint: &str,
    key: &str,
    request: &Value,
    timeout: &str,
) -> Result<String> {
    use std::io::Write;

    let key = key.trim();
    ensure!(!key.is_empty(), "missing_llm_api_key");
    ensure!(
        key.bytes().all(|b| b.is_ascii_graphic()),
        "invalid_llm_api_key"
    );
    // Put credentials and chat content on stdin, not in argv. Disable user curl
    // configuration and redirects; a probe must never forward the credential.
    let escape = |value: &str| value.replace('\\', "\\\\").replace('"', "\\\"");
    let config = format!(
        "header = \"Authorization: Bearer {}\"\ndata-binary = \"{}\"\n",
        escape(key),
        escape(&serde_json::to_string(request)?)
    );
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "-q",
            "--silent",
            "--proto",
            "=http,https",
            "--globoff",
            "--max-time",
            timeout,
            "--max-filesize",
            "1048576",
            "--header",
            "Content-Type: application/json",
            "--write-out",
            "\n%{http_code}",
            "--config",
            "-",
            "--",
            endpoint,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .context("llm_http_client_unavailable")?;
    let written = child
        .stdin
        .take()
        .context("llm_http_client_unavailable")?
        .write_all(config.as_bytes());
    let output = child.wait_with_output()?;
    if !output.status.success() {
        bail!(
            "llm_request_failed (curl exit {})",
            output.status.code().unwrap_or(-1)
        );
    }
    written.context("llm_request_failed")?;
    let split = output
        .stdout
        .iter()
        .rposition(|b| *b == b'\n')
        .context("invalid_llm_response")?;
    let (body, status) = output.stdout.split_at(split);
    let status = std::str::from_utf8(&status[1..])
        .context("invalid_llm_response")?
        .parse::<u16>()
        .context("invalid_llm_response")?;
    ensure!((200..300).contains(&status), "llm_http_status_{status}");
    let response: Value = serde_json::from_slice(body).context("invalid_llm_json")?;
    Ok(response["choices"][0]["message"]["content"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .context("empty_llm_content")?
        .to_owned())
}

fn call_openai_compat_summary(
    llm: &wechat_store::SummaryLlmConfig,
    rule_name: &str,
    focus: &str,
    lines: &[Value],
) -> Result<(String, Option<Value>)> {
    let endpoint = summary_llm_endpoint(&llm.base_url)?;
    let model = summary_llm_model(&llm.model);

    let system_prompt = "你是只读中文聊天总结助手。请严格基于输入的聊天记录生成结构化总结，区分本人与对方，保留关键时间、金额、约定和待办事项，不虚构未提及的事实。仅输出JSON对象：{\"abstract\":\"2-4句整体摘要\",\"key_points\":[\"重点1\",\"重点2\"],\"todos\":[{\"text\":\"待办内容\",\"owner\":\"负责人或未明确\",\"due\":\"截止时间或未明确\"}],\"open_questions\":[\"待确认问题\"]}。不要输出Markdown代码块。";
    let user_payload = json!({
        "rule": rule_name,
        "focus": focus,
        "messages": lines,
    });
    let request = json!({
        "model": model,
        "messages": [
            { "role": "system", "content": system_prompt },
            { "role": "user", "content": serde_json::to_string(&user_payload)? }
        ],
        "response_format": { "type": "json_object" },
        "stream": false,
        "max_tokens": 3000
    });

    let content = request_llm_content(&endpoint, &llm.api_key, &request, "90")?;

    let cleaned = content
        .trim_start_matches("```json")
        .trim_start_matches("```")
        .trim_end_matches("```")
        .trim();
    if let Ok(parsed) = serde_json::from_str::<Value>(cleaned) {
        let mut formatted = format!("【{}】\n", rule_name);
        if let Some(abs) = parsed["abstract"].as_str().filter(|s| !s.is_empty()) {
            formatted.push_str(&format!("{abs}\n"));
        }
        if let Some(points) = parsed["key_points"].as_array().filter(|a| !a.is_empty()) {
            formatted.push_str("\n关键要点：\n");
            for p in points {
                if let Some(s) = p.as_str().or_else(|| p["text"].as_str()) {
                    formatted.push_str(&format!("• {s}\n"));
                }
            }
        }
        if let Some(todos) = parsed["todos"].as_array().filter(|a| !a.is_empty()) {
            formatted.push_str("\n待办事项：\n");
            for t in todos {
                let text = t["text"].as_str().or_else(|| t.as_str()).unwrap_or("");
                if text.is_empty() {
                    continue;
                }
                let owner = t["owner"].as_str().unwrap_or("未明确");
                let due = t["due"].as_str().unwrap_or("未明确");
                formatted.push_str(&format!("• {text}（负责人：{owner}，时间：{due}）\n"));
            }
        }
        if let Some(open) = parsed["open_questions"]
            .as_array()
            .filter(|a| !a.is_empty())
        {
            formatted.push_str("\n待确认：\n");
            for q in open {
                if let Some(s) = q.as_str().or_else(|| q["text"].as_str()) {
                    formatted.push_str(&format!("• {s}\n"));
                }
            }
        }
        Ok((formatted.trim().to_owned(), Some(parsed)))
    } else {
        Ok((format!("【{}】\n{}", rule_name, cleaned), None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scheduled_summary_collects_wcdb_messages_without_a_profile() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = Arc::new(wechat_store::Store::open(&dir.path().join("data"))?);
        store.create_account("test")?;
        let mirror = wechat_wcdb_sync::WcdbSyncStore::open_for_account(&store.root, "test")?;
        let mut rows = Vec::new();
        for (id, time, recalled, body) in [
            (1, 9, false, "out of window"),
            (2, 10, false, "first"),
            (3, 11, true, "a recalled body"),
            (4, 12, false, " "),
            (5, 14, false, "last"),
            (6, 15, false, "after cutoff"),
        ] {
            rows.push(serde_json::from_value(json!({
                "threadId": "peer", "serverId": id.to_string(), "localId": id,
                "dbShard": "message/message_0.db", "tableName": "Msg_fixture",
                "type": 1, "body": body, "isRecalled": recalled,
                "createdAt": time, "syncedAt": "1970-01-01T00:01:00Z"
            }))?);
        }
        mirror.upsert_shard_batch(&rows, &[])?;
        let core = Core::new(store, None)?;
        let lines =
            collect_summary_messages(&core, "test", &["peer".into(), "peer".into()], 10, 15)?;
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0]["text"], "first");
        assert_eq!(lines[0]["speaker"], "peer");
        assert_eq!(lines[1]["text"], "last");
        assert_eq!(lines[1]["time"], "1970-01-01T00:00:14+00:00");
        Ok(())
    }

    #[test]
    fn summary_input_normalizes_endpoints_and_deduplicates_recipients() {
        for (base, endpoint) in [
            (
                "https://api.deepseek.com",
                "https://api.deepseek.com/chat/completions",
            ),
            (
                "https://api.deepseek.com/v1/",
                "https://api.deepseek.com/v1/chat/completions",
            ),
            (
                "https://api.deepseek.com/v1/chat/completions",
                "https://api.deepseek.com/v1/chat/completions",
            ),
        ] {
            assert_eq!(summary_llm_endpoint(base).unwrap(), endpoint);
        }
        assert!(summary_llm_endpoint("https://user:password@host/v1").is_err());
        assert!(summary_llm_endpoint("http:///v1").is_err());
        let duplicate_ids = [" z ".into(), "a".into(), "z".into()];
        assert_eq!(
            validated_summary_recipients(&duplicate_ids).unwrap(),
            ["z", "a"]
        );
        assert!(validated_summary_recipients(&["peer invalid".into()]).is_err());
    }

    #[tokio::test]
    async fn summary_resend_with_deleted_rule_records_each_attempt_without_live_send() -> Result<()>
    {
        let dir = tempfile::tempdir()?;
        let store = Arc::new(wechat_store::Store::open(&dir.path().join("data"))?);
        store.create_account("test")?;
        let core = Core::new(store.clone(), None)?;
        store.save_summary_job(
            "test",
            &ScheduledSummaryJob {
                id: "job".into(),
                rule_id: "deleted".into(),
                rule_name: "Synthetic".into(),
                window_start: 0,
                window_end: 1,
                state: "completed".into(),
                preview: false,
                summary_text: "Synthetic".into(),
                summary_json: None,
                message_count: 1,
                delivery_status: "none".into(),
                error: None,
                created_at: 1,
                updated_at: String::new(),
                deliveries: vec![],
            },
        )?;
        assert!(core
            .send_summary_job_to_recipients("test", "job")
            .await
            .is_err());
        for attempt in 1..=2 {
            let result = core
                .send_summary_job_to_recipients_with_options(
                    "test",
                    "job",
                    Some(vec!["synthetic".into(), "synthetic".into()]),
                    true,
                )
                .await?;
            assert_eq!(result.delivery_status, "failed");
            assert!(result.error.is_some());
            assert_eq!(result.deliveries.len(), attempt);
            assert_eq!(result.deliveries[0].recipient_id, "synthetic");
            assert!(result.deliveries[0].is_test);
            if attempt == 2 {
                assert!(result.deliveries[0].id > result.deliveries[1].id);
            }
        }
        Ok(())
    }

    #[test]
    fn keyword_push_matcher_respects_pause_self_effective_at_and_rules() {
        let mut cfg = KeywordPushConfig {
            paused: false,
            keywords: "合同，报价;urgent".into(),
            forward_contacts: "wxid_vip".into(),
            forward_chatrooms: "12345@chatroom".into(),
            effective_at: 1000,
            ..Default::default()
        };
        assert!(evaluate_keyword_push_match(&cfg, "wxid_a", "请看合同", 1001, true).is_none());
        assert!(evaluate_keyword_push_match(&cfg, "wxid_a", "请看合同", 999, false).is_none());
        assert_eq!(
            evaluate_keyword_push_match(&cfg, "wxid_a", "请看合同", 1001, false).as_deref(),
            Some("合同")
        );
        assert_eq!(
            evaluate_keyword_push_match(&cfg, "wxid_vip", "你好", 1001, false).as_deref(),
            Some("contact:wxid_vip")
        );
        assert_eq!(
            evaluate_keyword_push_match(&cfg, "12345@chatroom", "大家好", 1001, false).as_deref(),
            Some("chatroom:12345@chatroom")
        );
        cfg.paused = true;
        assert!(evaluate_keyword_push_match(&cfg, "wxid_a", "请看合同", 1001, false).is_none());
    }
}
