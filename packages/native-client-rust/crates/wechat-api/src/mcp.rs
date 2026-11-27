//! Local & Remote Streamable HTTP MCP Server (`2025-06-18`) mounted at `/mcp`,
//! modeled after `chatlog_alpha-private` (`mcp_settings.go`, `mcp_remote.go`, `mcp_service.go`).
//!
//! Supports:
//! - Standard `agent-wechat` owner/scoped Bearer tokens (backwards compatible)
//! - Dedicated per-account local MCP token and independent remote MCP token
//! - Remote HTTPS origin binding & CORS headers
//! - Automatic import of `~/.chatlog/mcp/<sha256(account)>.json` and `~/.chatlog/remote-access/`
use crate::{ApiError, ApiResult, ApiRoute, App, Claims};
use axum::{
    extract::{Path, State},
    http::{header, uri::Authority, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Extension, Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    io::Write,
    process::{Command, Stdio},
    time::Instant,
};
use subtle::ConstantTimeEq;
use wechat_store::{AccessToken, McpAccountSettings, MentionQuery};
use wechat_wcdb_sync::{discover_local_chatlog_extra_config, WcdbDiffKind};

const MCP_PROTOCOL_VERSION: &str = "2025-06-18";

#[derive(Deserialize)]
struct JsonRpcRequest {
    jsonrpc: String,
    #[serde(default)]
    id: Option<Value>,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct JsonRpcResponse {
    jsonrpc: &'static str,
    id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<JsonRpcError>,
}

#[derive(Serialize)]
struct JsonRpcError {
    code: i32,
    message: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct UpdateMcpSettingsRequest {
    enabled: bool,
    writes_enabled: Option<bool>,
    rotate_local_token: Option<bool>,
    remote_enabled: Option<bool>,
    remote_origin: Option<String>,
    rotate_remote_token: Option<bool>,
}

fn generate_hex_token_64() -> String {
    use rand::RngCore;
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn normalize_remote_origin(raw: &str) -> Result<String, &'static str> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    if !trimmed.starts_with("https://") {
        return Err("remote_origin_must_be_https");
    }
    let authority = &trimmed["https://".len()..];
    if trimmed.len() > 256
        || authority.contains(['@', '/', '?', '#', '\\'])
        || authority.parse::<Authority>().is_err()
    {
        return Err("invalid_remote_origin");
    }
    Ok(trimmed.to_owned())
}

/// Load or initialize per-account MCP settings, auto-reading `~/.chatlog/mcp/` if never configured.
pub(crate) fn ensure_mcp_settings(app: &App, account: &str) -> anyhow::Result<McpAccountSettings> {
    if let Some(existing) = app.core.store.load_mcp_settings(account)? {
        if !existing.local_token.is_empty() {
            return Ok(existing);
        }
    }
    let own = app.core.profile_username(account).ok().flatten();
    let extra = discover_local_chatlog_extra_config(own.as_deref());
    let imported = extra.mcp_token.is_some() || extra.mcp_remote_origin.is_some();
    let local_token = extra
        .mcp_token
        .filter(|t| t.len() >= 32)
        .unwrap_or_else(generate_hex_token_64);
    let remote_origin = extra.mcp_remote_origin.unwrap_or_default();
    let remote_token = extra
        .mcp_remote_token
        .filter(|t| t.len() >= 32 && t != &local_token)
        .unwrap_or_default();
    let remote_enabled = extra.mcp_remote_enabled.unwrap_or(false)
        && !remote_origin.is_empty()
        && !remote_token.is_empty();
    let cfg = McpAccountSettings {
        enabled: extra.mcp_enabled.unwrap_or(true),
        writes_enabled: extra.mcp_writes.unwrap_or(false),
        local_token,
        remote_enabled,
        remote_token,
        remote_origin,
        imported_from_chatlog: imported,
        updated_at: chrono::Utc::now().to_rfc3339(),
    };
    app.core.store.save_mcp_settings(account, &cfg)?;
    Ok(cfg)
}

/// Authenticate a Bearer token against per-account local or remote MCP tokens.
pub(crate) fn authenticate_mcp_token(app: &App, token: &str) -> Option<Claims> {
    if token.len() < 32 || token.len() > 256 {
        return None;
    }
    let accounts = app.core.store.accounts().ok()?;
    for acc in accounts {
        let Ok(Some(cfg)) = app.core.store.load_mcp_settings(&acc.id) else {
            continue;
        };
        if !cfg.enabled {
            continue;
        }
        let local_match = !cfg.local_token.is_empty()
            && cfg.local_token.len() == token.len()
            && bool::from(cfg.local_token.as_bytes().ct_eq(token.as_bytes()));
        let remote_match = cfg.remote_enabled
            && !cfg.remote_token.is_empty()
            && cfg.remote_token.len() == token.len()
            && bool::from(cfg.remote_token.as_bytes().ct_eq(token.as_bytes()));
        if local_match || remote_match {
            let mut scopes = vec!["read".to_owned()];
            if cfg.writes_enabled {
                scopes.push("send".to_owned());
            }
            return Some(Claims {
                grant: Some(AccessToken {
                    id: if remote_match {
                        format!("mcp-remote:{}", acc.id)
                    } else {
                        format!("mcp-local:{}", acc.id)
                    },
                    name: if remote_match {
                        "remote-mcp".into()
                    } else {
                        "local-mcp".into()
                    },
                    digest: String::new(),
                    accounts: vec![acc.id],
                    scopes,
                    expires_at: None,
                    revoked: false,
                }),
            });
        }
    }
    None
}

fn with_cors(mut resp: Response) -> Response {
    let h = resp.headers_mut();
    h.insert(
        header::ACCESS_CONTROL_ALLOW_ORIGIN,
        header::HeaderValue::from_static("*"),
    );
    h.insert(
        header::ACCESS_CONTROL_ALLOW_METHODS,
        header::HeaderValue::from_static("POST, GET, OPTIONS"),
    );
    h.insert(
        header::ACCESS_CONTROL_ALLOW_HEADERS,
        header::HeaderValue::from_static("Authorization, Content-Type, Accept, Mcp-Session-Id"),
    );
    h.insert(
        header::CACHE_CONTROL,
        header::HeaderValue::from_static("no-store"),
    );
    resp
}

fn rpc_ok(id: Value, result: Value) -> JsonRpcResponse {
    JsonRpcResponse {
        jsonrpc: "2.0",
        id,
        result: Some(result),
        error: None,
    }
}

fn rpc_err(id: Value, code: i32, message: impl Into<String>) -> JsonRpcResponse {
    JsonRpcResponse {
        jsonrpc: "2.0",
        id,
        result: None,
        error: Some(JsonRpcError {
            code,
            message: message.into(),
        }),
    }
}

fn tool_text(payload: &Value) -> Value {
    json!({
        "content": [{
            "type": "text",
            "text": serde_json::to_string_pretty(payload).unwrap_or_else(|_| "{}".into()),
        }],
        "structuredContent": payload,
    })
}

fn tool_error(message: impl Into<String>) -> Value {
    json!({
        "isError": true,
        "content": [{
            "type": "text",
            "text": message.into(),
        }],
    })
}

fn tool_catalog(claims: &Claims) -> Vec<Value> {
    let mut tools = Vec::new();
    let can_read = claims.require(None, "read").is_ok();
    let can_send = claims.require(None, "send").is_ok();

    if can_read {
        tools.push(json!({
            "name": "wechat_accounts",
            "description": "List registered WeChat accounts and their connection status.",
            "inputSchema": {
                "type": "object",
                "properties": {},
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_threads",
            "description": "List recent chats (direct, group, system) for an account.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "search": { "type": "string" },
                    "kind": { "type": "string", "enum": ["direct", "group", "system"] },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200 }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_messages",
            "description": "Read saved messages in a specific chat thread, newest first.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "threadId": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200 },
                    "cursor": { "type": "string" }
                },
                "required": ["accountId", "threadId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_search_messages",
            "description": "Search locally saved messages across all chats or within one thread.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "query": { "type": "string" },
                    "threadId": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200 }
                },
                "required": ["accountId", "query"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_mentions",
            "description": "List indexed group @me and @all mention records for an account.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "kind": { "type": "string", "enum": ["direct", "all"] },
                    "query": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
                    "cursor": { "type": "string" }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_recalled_snapshots",
            "description": "List locally retained original message snapshots captured before recall.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "threadId": { "type": "string" },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200 }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_wcdb_sync_status",
            "description": "Inspect macOS native WCDB 4.x incremental sync status and diff counts.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_wcdb_sync_diffs",
            "description": "List message differences between native macOS WCDB and agent-wechat.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "threadId": { "type": "string" },
                    "kind": { "type": "string", "enum": ["matched", "native_only", "agent_only", "content_diff"] },
                    "limit": { "type": "integer", "minimum": 1, "maximum": 200 }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_keyword_push_status",
            "description": "Read the account's keyword message push rules and recent delivery logs.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "logLimit": { "type": "integer", "minimum": 1, "maximum": 100 }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_scheduled_summaries",
            "description": "List scheduled chat summary rules and recent summary job results.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "jobLimit": { "type": "integer", "minimum": 1, "maximum": 100 }
                },
                "required": ["accountId"],
                "additionalProperties": false
            }
        }));
    }

    if can_send {
        tools.push(json!({
            "name": "wechat_send_text",
            "description": "Send a text message to a chat thread with mandatory idempotencyKey.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "threadId": { "type": "string" },
                    "text": { "type": "string" },
                    "idempotencyKey": { "type": "string" }
                },
                "required": ["accountId", "threadId", "text", "idempotencyKey"],
                "additionalProperties": false
            }
        }));
        tools.push(json!({
            "name": "wechat_scheduled_summary_run",
            "description": "Run a scheduled summary rule immediately (preview by default; set sendNow=true to send to configured recipients).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "accountId": { "type": "string" },
                    "ruleId": { "type": "string" },
                    "sendNow": { "type": "boolean" }
                },
                "required": ["accountId", "ruleId"],
                "additionalProperties": false
            }
        }));
    }

    tools
}

async fn handle_mcp_options() -> Response {
    with_cors(StatusCode::NO_CONTENT.into_response())
}

async fn handle_mcp_get() -> Response {
    with_cors(
        (
            StatusCode::METHOD_NOT_ALLOWED,
            [(header::ALLOW, "POST, OPTIONS")],
        )
            .into_response(),
    )
}

async fn handle_mcp(
    State(app): State<App>,
    Extension(claims): Extension<Claims>,
    Json(req): Json<JsonRpcRequest>,
) -> Response {
    let response = match execute_mcp_rpc(&app, &claims, req).await {
        Some(body) => Json(body).into_response(),
        None => StatusCode::ACCEPTED.into_response(),
    };
    with_cors(response)
}

async fn execute_mcp_rpc(
    app: &App,
    claims: &Claims,
    req: JsonRpcRequest,
) -> Option<JsonRpcResponse> {
    if req.jsonrpc != "2.0" {
        return Some(rpc_err(
            req.id.unwrap_or(Value::Null),
            -32600,
            "Invalid JSON-RPC version; expected 2.0",
        ));
    }

    // Notifications carry no `id` and expect HTTP 202 with empty body.
    if req.id.is_none() {
        return None;
    }
    let id = req.id.unwrap_or(Value::Null);

    Some(match req.method.as_str() {
        "initialize" => rpc_ok(
            id,
            json!({
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {
                    "tools": { "listChanged": false }
                },
                "serverInfo": {
                    "name": "agent-wechat",
                    "version": env!("CARGO_PKG_VERSION"),
                }
            }),
        ),
        "ping" => rpc_ok(id, json!({})),
        "tools/list" => rpc_ok(id, json!({ "tools": tool_catalog(claims) })),
        "tools/call" => {
            let Some(name) = req.params.get("name").and_then(Value::as_str) else {
                return Some(rpc_err(id, -32602, "missing tool name"));
            };
            let args = req
                .params
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| json!({}));
            let outcome = dispatch_tool(app, claims, name, &args).await;
            rpc_ok(id, outcome)
        }
        _ => rpc_err(id, -32601, format!("method not found: {}", req.method)),
    })
}

async fn dispatch_tool(app: &App, claims: &Claims, name: &str, args: &Value) -> Value {
    let require_str = |field: &str| -> Result<String, Value> {
        args.get(field)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .ok_or_else(|| tool_error(format!("missing required string argument: {field}")))
    };

    match name {
        "wechat_accounts" => {
            if claims.require(None, "read").is_err() {
                return tool_error("forbidden: read scope required");
            }
            match app.core.store.accounts() {
                Ok(accounts) => {
                    let mut items = Vec::new();
                    for acc in accounts {
                        if claims.require(Some(&acc.id), "read").is_ok() {
                            if let Ok(status) = app.core.account_status(&acc.id) {
                                items.push(status);
                            }
                        }
                    }
                    tool_text(&json!({ "items": items }))
                }
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_threads" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let query = wechat_core::CatalogQuery {
                limit: args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize),
                search: args
                    .get("search")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                thread_kind: args.get("kind").and_then(Value::as_str).map(str::to_owned),
                ..Default::default()
            };
            match app
                .core
                .read(&account.clone(), move |core| {
                    core.catalog_page(&account, "threads", None, &query)
                })
                .await
            {
                Ok(page) => tool_text(&page),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_messages" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let thread = match require_str("threadId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let query = wechat_core::CatalogQuery {
                limit: args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize),
                cursor: args
                    .get("cursor")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                ..Default::default()
            };
            match app
                .core
                .read(&account.clone(), move |core| {
                    crate::messages_with_wcdb(core, &account, Some(&thread), &query, true)
                })
                .await
            {
                Ok(page) => tool_text(&page),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_search_messages" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let q = match require_str("query") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let thread = args
                .get("threadId")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let query = wechat_core::CatalogQuery {
                limit: args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize),
                search: Some(q),
                ..Default::default()
            };
            match app
                .core
                .read(&account.clone(), move |core| {
                    crate::messages_with_wcdb(core, &account, thread.as_deref(), &query, false)
                })
                .await
            {
                Ok(page) => tool_text(&page),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_mentions" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let query = MentionQuery {
                kind: args.get("kind").and_then(Value::as_str).map(str::to_owned),
                query: args.get("query").and_then(Value::as_str).map(str::to_owned),
                limit: args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize),
                cursor: args
                    .get("cursor")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                thread_id: None,
            };
            match app.core.list_mentions(&account, &query) {
                Ok(page) => tool_text(&serde_json::to_value(page).unwrap_or(Value::Null)),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_recalled_snapshots" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let thread = args.get("threadId").and_then(Value::as_str);
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(50) as usize;
            match app.core.list_recalled_snapshots(&account, thread, limit) {
                Ok(items) => tool_text(&json!({ "items": items })),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_wcdb_sync_status" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            match app.wcdb_sync.status(&app.core.store.root, &account) {
                Ok(status) => tool_text(&serde_json::to_value(status).unwrap_or(Value::Null)),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_wcdb_sync_diffs" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let sync_store = match app.wcdb_sync.open_store(&app.core.store.root, &account) {
                Ok(s) => s,
                Err(e) => return tool_error(e.to_string()),
            };
            let thread = args.get("threadId").and_then(Value::as_str);
            let kind = args
                .get("kind")
                .and_then(Value::as_str)
                .map(WcdbDiffKind::parse);
            let limit = args.get("limit").and_then(Value::as_u64).unwrap_or(100) as usize;
            match sync_store.list_diffs(thread, kind, limit) {
                Ok(items) => tool_text(&json!({ "items": items })),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_keyword_push_status" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let limit = args.get("logLimit").and_then(Value::as_u64).unwrap_or(20) as usize;
            let cfg = app.core.store.load_keyword_push_config(&account);
            let logs = app.core.store.list_keyword_push_logs(&account, limit);
            match (cfg, logs) {
                (Ok(c), Ok(l)) => tool_text(&json!({ "config": c, "logs": l })),
                (Err(e), _) | (_, Err(e)) => tool_error(e.to_string()),
            }
        }
        "wechat_scheduled_summaries" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "read").is_err() {
                return tool_error("forbidden: read scope required for this account");
            }
            let limit = args.get("jobLimit").and_then(Value::as_u64).unwrap_or(20) as usize;
            let rules = app.core.store.list_summary_rules(&account);
            let jobs = app.core.store.list_summary_jobs(&account, limit);
            match (rules, jobs) {
                (Ok(r), Ok(j)) => tool_text(&json!({ "rules": r, "jobs": j })),
                (Err(e), _) | (_, Err(e)) => tool_error(e.to_string()),
            }
        }
        "wechat_scheduled_summary_run" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let rule_id = match require_str("ruleId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let send_now = args
                .get("sendNow")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if claims.require(Some(&account), "send").is_err() {
                return tool_error("forbidden: send scope required for this account");
            }
            match app
                .core
                .run_scheduled_summary_job(&account, &rule_id, !send_now, send_now)
                .await
            {
                Ok(job) => tool_text(&serde_json::to_value(job).unwrap_or(Value::Null)),
                Err(e) => tool_error(e.to_string()),
            }
        }
        "wechat_send_text" => {
            let account = match require_str("accountId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let thread = match require_str("threadId") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let text = match require_str("text") {
                Ok(v) => v,
                Err(e) => return e,
            };
            let key = match require_str("idempotencyKey") {
                Ok(v) => v,
                Err(e) => return e,
            };
            if claims.require(Some(&account), "send").is_err() {
                return tool_error("forbidden: send scope required for this account");
            }
            match app.core.send_text(&account, &key, &thread, &text).await {
                Ok(intent) => tool_text(&serde_json::to_value(intent).unwrap_or(Value::Null)),
                Err(e) => tool_error(e.to_string()),
            }
        }
        _ => tool_error(format!("unknown tool: {name}")),
    }
}

// ── Per-Account Local & Remote MCP Management API ───────────────────────────

fn local_endpoint_from_headers(headers: &HeaderMap) -> String {
    let host = headers
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
        .filter(|s| !s.is_empty())
        .unwrap_or("127.0.0.1:4197");
    format!("http://{host}/mcp")
}

async fn get_mcp_settings(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    headers: HeaderMap,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let cfg = ensure_mcp_settings(&app, &a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = discover_local_chatlog_extra_config(own.as_deref());
    let local_endpoint = local_endpoint_from_headers(&headers);
    let remote_endpoint = if cfg.remote_origin.is_empty() {
        String::new()
    } else {
        format!("{}/mcp", cfg.remote_origin.trim_end_matches('/'))
    };
    Ok(Json(json!({
        "accountId": a,
        "enabled": cfg.enabled,
        "writesEnabled": cfg.writes_enabled,
        "localEndpoint": local_endpoint,
        "localTokenSet": !cfg.local_token.is_empty(),
        "localToken": cfg.local_token,
        "remoteEnabled": cfg.remote_enabled,
        "remoteOrigin": cfg.remote_origin,
        "remoteEndpoint": remote_endpoint,
        "remoteTokenSet": !cfg.remote_token.is_empty(),
        "remoteToken": if cfg.remote_enabled { cfg.remote_token.clone() } else { String::new() },
        "importedFromChatlog": cfg.imported_from_chatlog,
        "updatedAt": cfg.updated_at,
        "chatlogDetected": extra.found,
        "chatlogHasMcp": extra.mcp_token.is_some() || extra.mcp_remote_origin.is_some(),
        "chatlogRemoteOrigin": extra.mcp_remote_origin,
        "tools": tool_catalog(&Claims { grant: None }),
    })))
}

async fn update_mcp_settings(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    headers: HeaderMap,
    Json(req): Json<UpdateMcpSettingsRequest>,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let mut cfg = ensure_mcp_settings(&app, &a)?;
    cfg.enabled = req.enabled;
    if let Some(w) = req.writes_enabled {
        cfg.writes_enabled = w;
    }
    if req.rotate_local_token.unwrap_or(false) || cfg.local_token.is_empty() {
        cfg.local_token = generate_hex_token_64();
    }
    if let Some(ref origin) = req.remote_origin {
        cfg.remote_origin = normalize_remote_origin(origin)
            .map_err(|code| ApiError(StatusCode::BAD_REQUEST, code))?;
    }
    let next_remote = req.remote_enabled.unwrap_or(cfg.remote_enabled);
    if !cfg.enabled {
        cfg.remote_enabled = false;
    } else {
        cfg.remote_enabled = next_remote;
    }
    if cfg.remote_enabled {
        if cfg.remote_origin.is_empty() {
            return Err(ApiError(StatusCode::BAD_REQUEST, "remote_origin_required"));
        }
        if cfg.remote_token.is_empty()
            || cfg.remote_token == cfg.local_token
            || req.rotate_remote_token.unwrap_or(false)
        {
            cfg.remote_token = generate_hex_token_64();
        }
    } else if req.rotate_remote_token.unwrap_or(false) {
        cfg.remote_token = generate_hex_token_64();
    }
    cfg.updated_at = chrono::Utc::now().to_rfc3339();
    app.core.store.save_mcp_settings(&a, &cfg)?;

    let local_endpoint = local_endpoint_from_headers(&headers);
    let remote_endpoint = if cfg.remote_origin.is_empty() {
        String::new()
    } else {
        format!("{}/mcp", cfg.remote_origin.trim_end_matches('/'))
    };
    Ok(Json(json!({
        "accountId": a,
        "enabled": cfg.enabled,
        "writesEnabled": cfg.writes_enabled,
        "localEndpoint": local_endpoint,
        "localTokenSet": !cfg.local_token.is_empty(),
        "localToken": if cfg.enabled { cfg.local_token } else { String::new() },
        "remoteEnabled": cfg.remote_enabled,
        "remoteOrigin": cfg.remote_origin,
        "remoteEndpoint": remote_endpoint,
        "remoteTokenSet": !cfg.remote_token.is_empty(),
        "remoteToken": if cfg.remote_enabled { cfg.remote_token } else { String::new() },
        "importedFromChatlog": cfg.imported_from_chatlog,
        "updatedAt": cfg.updated_at,
    })))
}

async fn import_mcp_from_chatlog(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    headers: HeaderMap,
) -> ApiResult<Json<Value>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let own = app.core.profile_username(&a).ok().flatten();
    let extra = discover_local_chatlog_extra_config(own.as_deref());
    if !extra.found {
        return Err(ApiError(StatusCode::NOT_FOUND, "chatlog_config_not_found"));
    }
    let mut cfg = ensure_mcp_settings(&app, &a)?;
    if let Some(en) = extra.mcp_enabled {
        cfg.enabled = en;
    }
    if let Some(w) = extra.mcp_writes {
        cfg.writes_enabled = w;
    }
    if let Some(t) = extra.mcp_token.filter(|s| s.len() >= 32) {
        cfg.local_token = t;
    }
    if let Some(origin) = extra.mcp_remote_origin {
        if let Ok(norm) = normalize_remote_origin(&origin) {
            cfg.remote_origin = norm;
        }
    }
    if let Some(rt) = extra
        .mcp_remote_token
        .filter(|s| s.len() >= 32 && s != &cfg.local_token)
    {
        cfg.remote_token = rt;
    }
    if let Some(ren) = extra.mcp_remote_enabled {
        cfg.remote_enabled = ren && cfg.enabled && !cfg.remote_origin.is_empty();
        if cfg.remote_enabled && cfg.remote_token.is_empty() {
            cfg.remote_token = generate_hex_token_64();
        }
    }
    cfg.imported_from_chatlog = true;
    cfg.updated_at = chrono::Utc::now().to_rfc3339();
    app.core.store.save_mcp_settings(&a, &cfg)?;

    let local_endpoint = local_endpoint_from_headers(&headers);
    let remote_endpoint = if cfg.remote_origin.is_empty() {
        String::new()
    } else {
        format!("{}/mcp", cfg.remote_origin.trim_end_matches('/'))
    };
    Ok(Json(json!({
        "imported": true,
        "matchedAccount": extra.matched_account,
        "accountId": a,
        "enabled": cfg.enabled,
        "writesEnabled": cfg.writes_enabled,
        "localEndpoint": local_endpoint,
        "localTokenSet": !cfg.local_token.is_empty(),
        "localToken": cfg.local_token,
        "remoteEnabled": cfg.remote_enabled,
        "remoteOrigin": cfg.remote_origin,
        "remoteEndpoint": remote_endpoint,
        "remoteTokenSet": !cfg.remote_token.is_empty(),
        "remoteToken": if cfg.remote_enabled { cfg.remote_token } else { String::new() },
        "importedFromChatlog": cfg.imported_from_chatlog,
        "updatedAt": cfg.updated_at,
    })))
}

#[derive(Clone, Copy, Default, Deserialize, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
enum McpTestTarget {
    #[default]
    Local,
    Remote,
}

#[derive(Default, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct McpTestRequest {
    /// Test the local dispatcher (default) or the configured HTTPS endpoint.
    #[serde(default)]
    target: McpTestTarget,
    /// Override the saved remote HTTPS origin for this test.
    remote_origin: Option<String>,
}

#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
struct McpTestStep {
    name: &'static str,
    ok: bool,
    detail: String,
}

#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub(crate) struct McpTestResult {
    ok: bool,
    target: McpTestTarget,
    endpoint: String,
    latency_ms: u128,
    #[serde(skip_serializing_if = "Option::is_none")]
    http_status: Option<u16>,
    protocol_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    server_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    server_version: Option<String>,
    tool_count: usize,
    writes_enabled: bool,
    steps: Vec<McpTestStep>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

impl McpTestResult {
    fn step(&mut self, name: &'static str, detail: impl Into<String>) {
        self.steps.push(McpTestStep {
            name,
            ok: true,
            detail: detail.into(),
        });
    }

    fn failed(mut self, name: &'static str, detail: impl Into<String>, start: Instant) -> Self {
        let detail = detail.into();
        self.steps.push(McpTestStep {
            name,
            ok: false,
            detail: detail.clone(),
        });
        self.error = Some(detail);
        self.latency_ms = start.elapsed().as_millis();
        self
    }

    fn initialized(&mut self, result: &Value) -> Result<(), &'static str> {
        self.protocol_version = result["protocolVersion"].as_str().map(str::to_owned);
        if self.protocol_version.as_deref() != Some(MCP_PROTOCOL_VERSION) {
            return Err("MCP initialize did not negotiate protocol 2025-06-18");
        }
        self.server_name = result["serverInfo"]["name"].as_str().map(str::to_owned);
        self.server_version = result["serverInfo"]["version"].as_str().map(str::to_owned);
        self.step("initialize", MCP_PROTOCOL_VERSION);
        Ok(())
    }

    fn listed(&mut self, result: &Value) -> Result<(), &'static str> {
        let tools = result["tools"]
            .as_array()
            .ok_or("MCP tools/list returned no tools array")?;
        self.tool_count = tools.len();
        self.writes_enabled = tools.iter().any(|tool| tool["name"] == "wechat_send_text");
        self.step("tools/list", format!("{} tools", self.tool_count));
        Ok(())
    }
}

fn mcp_probe_request(id: u32, method: &str) -> JsonRpcRequest {
    JsonRpcRequest {
        jsonrpc: "2.0".into(),
        id: Some(json!(id)),
        method: method.into(),
        params: if method == "initialize" {
            json!({
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {},
                "clientInfo": {"name": "agent-wechat-connectivity-test", "version": env!("CARGO_PKG_VERSION")},
            })
        } else {
            json!({})
        },
    }
}

async fn test_mcp_connection(
    State(app): State<App>,
    Extension(c): Extension<Claims>,
    Path(a): Path<String>,
    headers: HeaderMap,
    body: Option<Json<McpTestRequest>>,
) -> ApiResult<Json<McpTestResult>> {
    c.require(Some(&a), "read")?;
    app.core.store.account(&a)?;
    let cfg = ensure_mcp_settings(&app, &a)?;
    let req = body.map(|body| body.0).unwrap_or_default();
    let start = Instant::now();
    let mut result = McpTestResult {
        ok: false,
        target: req.target,
        endpoint: String::new(),
        latency_ms: 0,
        http_status: None,
        protocol_version: None,
        server_name: None,
        server_version: None,
        tool_count: 0,
        writes_enabled: cfg.writes_enabled,
        steps: Vec::new(),
        error: None,
    };

    match req.target {
        McpTestTarget::Local => {
            // Host is only a display hint. Do not forward the local bearer token
            // to a socket chosen by the incoming HTTP request.
            result.endpoint = local_endpoint_from_headers(&headers);
            if !cfg.enabled || cfg.local_token.is_empty() {
                return Ok(Json(result.failed(
                    "auth",
                    "本地 MCP 服务未启用，请先启用并保存配置",
                    start,
                )));
            }
            let auth = authenticate_mcp_token(&app, &cfg.local_token).filter(|claims| {
                claims.require(Some(&a), "read").is_ok()
                    && claims.require(Some(&a), "send").is_ok() == cfg.writes_enabled
            });
            let Some(claims) = auth else {
                return Ok(Json(result.failed(
                    "auth",
                    "Local MCP token or account scopes are invalid",
                    start,
                )));
            };
            result.step(
                "auth",
                "Local token and account scopes verified (in process)",
            );
            for (id, name) in [(1, "initialize"), (2, "ping"), (3, "tools/list")] {
                let rpc = execute_mcp_rpc(&app, &claims, mcp_probe_request(id, name)).await;
                let Some(payload) = rpc.and_then(|envelope| envelope.result) else {
                    return Ok(Json(result.failed(
                        name,
                        "Local MCP JSON-RPC request failed",
                        start,
                    )));
                };
                let step = match name {
                    "initialize" => result.initialized(&payload),
                    "tools/list" => result.listed(&payload),
                    _ => {
                        result.step(name, "MCP ping responded");
                        Ok(())
                    }
                };
                if let Err(error) = step {
                    return Ok(Json(result.failed(name, error, start)));
                }
            }
        }
        McpTestTarget::Remote => {
            if !cfg.enabled || !cfg.remote_enabled {
                return Ok(Json(result.failed(
                    "config",
                    "Remote MCP is disabled",
                    start,
                )));
            }
            let origin = req
                .remote_origin
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&cfg.remote_origin);
            let origin = match normalize_remote_origin(origin) {
                Ok(origin) if !origin.is_empty() => origin,
                Ok(_) => {
                    return Ok(Json(result.failed(
                        "config",
                        "Remote MCP origin is missing",
                        start,
                    )))
                }
                Err(error) => return Ok(Json(result.failed("config", error, start))),
            };
            result.endpoint = format!("{origin}/mcp");
            if cfg.remote_token.is_empty() {
                return Ok(Json(result.failed(
                    "config",
                    "Remote MCP token is missing",
                    start,
                )));
            }
            // An outbound request sends a stored bearer credential. Require
            // account administration rather than granting that to read tokens.
            c.require(Some(&a), "admin")?;
            let endpoint = result.endpoint.clone();
            let token = cfg.remote_token;
            result = tokio::task::spawn_blocking(move || {
                for (id, name) in [(1, "initialize"), (2, "tools/list")] {
                    let response = probe_remote_mcp(
                        &endpoint,
                        &token,
                        mcp_probe_request(id, name),
                        &mut result.http_status,
                    );
                    let step = response.and_then(|value| {
                        if name == "initialize" {
                            result.initialized(&value)
                        } else {
                            result.listed(&value)
                        }
                        .map_err(str::to_owned)
                    });
                    if let Err(error) = step {
                        return result.failed(name, error, start);
                    }
                }
                result.ok = true;
                result.latency_ms = start.elapsed().as_millis();
                result
            })
            .await
            .map_err(|_| ApiError(StatusCode::INTERNAL_SERVER_ERROR, "worker_failed"))?;
            return Ok(Json(result));
        }
    }

    result.ok = true;
    result.latency_ms = start.elapsed().as_millis();
    Ok(Json(result))
}

fn probe_remote_mcp(
    endpoint: &str,
    token: &str,
    request: JsonRpcRequest,
    status: &mut Option<u16>,
) -> Result<Value, String> {
    if token.is_empty()
        || !token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~+/=".contains(&b))
    {
        return Err("Remote MCP token has an invalid format".into());
    }
    let request_id = request.id.clone();
    let request = json!({
        "jsonrpc": request.jsonrpc, "id": request.id, "method": request.method, "params": request.params,
    });
    let mut child = Command::new("/usr/bin/curl")
        .args([
            "-q",
            "--silent",
            "--proto",
            "=https",
            "--globoff",
            "--max-time",
            "15",
            "--max-filesize",
            "1048576",
            "--header",
            "Content-Type: application/json",
            "--header",
            "Accept: application/json, text/event-stream",
            "--header",
            &format!("MCP-Protocol-Version: {MCP_PROTOCOL_VERSION}"),
            "--data-binary",
            &request.to_string(),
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
        .map_err(|_| "Could not start curl for remote MCP")?;
    let written = child
        .stdin
        .take()
        .ok_or("Could not open curl input")?
        .write_all(format!("header = \"Authorization: Bearer {token}\"\n").as_bytes());
    let output = child
        .wait_with_output()
        .map_err(|_| "Could not read remote MCP response")?;
    let raw = String::from_utf8_lossy(&output.stdout);
    let (body, http_status) = raw.rsplit_once('\n').unwrap_or((&raw, ""));
    *status = http_status.parse::<u16>().ok().filter(|code| *code != 0);
    if !output.status.success() {
        return Err(match output.status.code() {
            Some(5 | 6) => "Remote MCP DNS lookup failed".into(),
            Some(7) => "Could not connect to remote MCP".into(),
            Some(28) => "Remote MCP timed out".into(),
            Some(35 | 51 | 58 | 60 | 77 | 83 | 90 | 91) => {
                "Remote MCP TLS verification or handshake failed".into()
            }
            Some(code) => format!("Remote MCP request failed (curl exit {code})"),
            None => "Remote MCP request was interrupted".into(),
        });
    }
    written.map_err(|_| "Could not write remote MCP request")?;
    if *status != Some(200) {
        return Err(match status {
            Some(401) => "HTTP 401: remote MCP token was rejected".into(),
            Some(403) => "HTTP 403: remote MCP access was denied".into(),
            Some(404) => "HTTP 404: remote MCP endpoint was not found".into(),
            Some(502) => "HTTP 502: remote MCP gateway could not reach its upstream".into(),
            Some(code) => format!("HTTP {code}: remote MCP expected HTTP 200"),
            None => "Remote MCP did not return an HTTP status".into(),
        });
    }

    let response: Value = serde_json::from_str(body)
        .ok()
        .or_else(|| {
            body.lines()
                .filter_map(|line| line.strip_prefix("data:"))
                .filter_map(|data| serde_json::from_str::<Value>(data.trim()).ok())
                .find(|value| value.get("id") == request_id.as_ref())
        })
        .ok_or("Remote MCP did not return a JSON-RPC response")?;
    if response["jsonrpc"] != "2.0" || response.get("id") != request_id.as_ref() {
        return Err("Remote MCP returned an invalid JSON-RPC envelope".into());
    }
    if let Some(code) = response["error"]["code"].as_i64() {
        return Err(format!("Remote MCP JSON-RPC error {code}"));
    }
    response
        .get("result")
        .cloned()
        .ok_or_else(|| "Remote MCP did not return a JSON-RPC result".into())
}

pub(crate) fn routes() -> Router<App> {
    Router::new()
        .api_route(
            "/mcp",
            post(handle_mcp)
                .get(handle_mcp_get)
                .options(handle_mcp_options),
        )
        .api_route(
            "/v1/accounts/{a}/mcp/settings",
            get(get_mcp_settings).put(update_mcp_settings),
        )
        .api_route("/v1/accounts/{a}/mcp/test", post(test_mcp_connection))
        .api_route(
            "/v1/accounts/{a}/mcp/import-chatlog",
            post(import_mcp_from_chatlog),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use sha2::{Digest, Sha256};
    use std::sync::Arc;
    use tower::ServiceExt;

    const OWNER: &str = "0123456789abcdef0123456789abcdef";

    #[tokio::test]
    async fn mcp_messages_and_search_include_wcdb_only_rows() {
        let (_tmp, _core, app) = crate::wcdb_test_support::fixture(false);
        for (name, args, expected) in [
            (
                "wechat_messages",
                json!({"accountId":"one","threadId":"sample-peer","limit":1}),
                1,
            ),
            (
                "wechat_search_messages",
                json!({"accountId":"one","query":"mirror only"}),
                1,
            ),
            (
                "wechat_search_messages",
                json!({"accountId":"one","threadId":"sample-peer","query":"search"}),
                2,
            ),
        ] {
            let request = Request::builder()
                .method("POST")
                .uri("/mcp")
                .header(
                    "authorization",
                    format!("Bearer {}", crate::wcdb_test_support::TOKEN),
                )
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({
                        "jsonrpc":"2.0", "id":1, "method":"tools/call",
                        "params":{"name":name,"arguments":args}
                    })
                    .to_string(),
                ))
                .unwrap();
            let res = app.clone().oneshot(request).await.unwrap();
            assert_eq!(res.status(), StatusCode::OK);
            let rpc: Value =
                serde_json::from_slice(&res.into_body().collect().await.unwrap().to_bytes())
                    .unwrap();
            let page: Value =
                serde_json::from_str(rpc["result"]["content"][0]["text"].as_str().unwrap())
                    .unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), expected, "{page}");
            assert_eq!(page["items"][0]["serverId"], "22");
            assert_eq!(page["items"][0]["source"], "wcdb");
        }
    }

    #[tokio::test]
    async fn mcp_initialize_and_scope_filtered_tools_list() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Arc::new(wechat_store::Store::open(&tmp.path().join("data")).unwrap());
        store.create_account("one").unwrap();
        let read_token = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        store
            .issue_token(
                "mcp-read",
                &format!("{:x}", Sha256::digest(read_token.as_bytes())),
                &["one".into()],
                &["read".into()],
                None,
            )
            .unwrap();
        let core = wechat_core::Core::new(store, None).unwrap();
        let app = crate::router(core, OWNER);

        let init_req = Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("authorization", format!("Bearer {read_token}"))
            .header("content-type", "application/json")
            .body(Body::from(
                serde_json::to_vec(&json!({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {}
                }))
                .unwrap(),
            ))
            .unwrap();
        let init_res = app.clone().oneshot(init_req).await.unwrap();
        assert_eq!(init_res.status(), StatusCode::OK);
        let init_body: Value =
            serde_json::from_slice(&init_res.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        assert_eq!(init_body["result"]["protocolVersion"], MCP_PROTOCOL_VERSION);

        let list_req = Request::builder()
            .method("POST")
            .uri("/mcp")
            .header("authorization", format!("Bearer {read_token}"))
            .header("content-type", "application/json")
            .body(Body::from(
                serde_json::to_vec(&json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/list"
                }))
                .unwrap(),
            ))
            .unwrap();
        let list_res = app.oneshot(list_req).await.unwrap();
        let list_body: Value =
            serde_json::from_slice(&list_res.into_body().collect().await.unwrap().to_bytes())
                .unwrap();
        let names: Vec<&str> = list_body["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|t| t["name"].as_str())
            .collect();
        assert!(names.contains(&"wechat_mentions"));
        assert!(names.contains(&"wechat_recalled_snapshots"));
        assert!(names.contains(&"wechat_wcdb_sync_status"));
        assert!(names.contains(&"wechat_keyword_push_status"));
        assert!(names.contains(&"wechat_scheduled_summaries"));
        assert!(!names.contains(&"wechat_send_text"));
    }

    #[tokio::test]
    async fn dedicated_local_and_remote_mcp_tokens_authenticate_only_when_enabled() {
        let tmp = tempfile::tempdir().unwrap();
        let store = Arc::new(wechat_store::Store::open(&tmp.path().join("data")).unwrap());
        store.create_account("one").unwrap();
        let core = wechat_core::Core::new(store, None).unwrap();
        let app = crate::router(core, OWNER);

        let update_req = Request::builder()
            .method("PUT")
            .uri("/v1/accounts/one/mcp/settings")
            .header("authorization", format!("Bearer {OWNER}"))
            .header("content-type", "application/json")
            .body(Body::from(
                serde_json::to_vec(&json!({
                    "enabled": true,
                    "writesEnabled": false,
                    "remoteEnabled": true,
                    "remoteOrigin": "https://mcp.example.com"
                }))
                .unwrap(),
            ))
            .unwrap();
        let res = app.clone().oneshot(update_req).await.unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let cfg: Value =
            serde_json::from_slice(&res.into_body().collect().await.unwrap().to_bytes()).unwrap();
        let local_tok = cfg["localToken"].as_str().unwrap().to_owned();
        let remote_tok = cfg["remoteToken"].as_str().unwrap().to_owned();
        assert_eq!(local_tok.len(), 64);
        assert_eq!(remote_tok.len(), 64);
        assert_ne!(local_tok, remote_tok);

        for tok in [local_tok, remote_tok] {
            let ping = Request::builder()
                .method("POST")
                .uri("/mcp")
                .header("authorization", format!("Bearer {tok}"))
                .header("content-type", "application/json")
                .body(Body::from(
                    serde_json::to_vec(&json!({"jsonrpc":"2.0","id":9,"method":"ping"})).unwrap(),
                ))
                .unwrap();
            let resp = app.clone().oneshot(ping).await.unwrap();
            assert_eq!(resp.status(), StatusCode::OK);
        }
    }
}

#[cfg(test)]
mod connectivity_tests {
    use super::*;
    use axum::{body::Body, http::Request};
    use http_body_util::BodyExt;
    use std::sync::Arc;
    use tower::ServiceExt;
    use wechat_core::Core;

    #[tokio::test]
    async fn mcp_test_reports_local_success_and_configuration_failures() {
        const OWNER: &str = "synthetic-owner-for-mcp-connectivity-tests";
        let tmp = tempfile::tempdir().unwrap();
        let store = Arc::new(wechat_store::Store::open(&tmp.path().join("data")).unwrap());
        store.create_account("one").unwrap();
        let app = crate::router(Core::new(store.clone(), None).unwrap(), OWNER);
        let probe = |input: Value| {
            let app = app.clone();
            async move {
                let reply = app
                    .oneshot(
                        Request::post("/v1/accounts/one/mcp/test")
                            .header("authorization", format!("Bearer {OWNER}"))
                            .header("content-type", "application/json")
                            // An untrusted Host must never select a socket for the local token.
                            .header("host", "127.0.0.1:1")
                            .body(Body::from(input.to_string()))
                            .unwrap(),
                    )
                    .await
                    .unwrap();
                assert_eq!(reply.status(), StatusCode::OK);
                serde_json::from_slice::<Value>(
                    &reply.into_body().collect().await.unwrap().to_bytes(),
                )
                .unwrap()
            }
        };
        let mut cfg = McpAccountSettings {
            enabled: true,
            local_token: "a".repeat(64),
            ..Default::default()
        };
        store.save_mcp_settings("one", &cfg).unwrap();
        let local = probe(json!({})).await;
        assert_eq!(local["ok"], true);
        assert_eq!(local["target"], "local");
        assert_eq!(local["protocolVersion"], MCP_PROTOCOL_VERSION);
        assert!(local["toolCount"].as_u64().unwrap() >= 10);
        assert_eq!(local["writesEnabled"], false);
        assert_eq!(
            local["steps"]
                .as_array()
                .unwrap()
                .iter()
                .map(|s| s["name"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["auth", "initialize", "ping", "tools/list"]
        );
        assert!(local.get("httpStatus").is_none());
        assert_eq!(
            probe(json!({"target":"remote"})).await["error"],
            "Remote MCP is disabled"
        );

        cfg.remote_enabled = true;
        store.save_mcp_settings("one", &cfg).unwrap();
        let missing = probe(json!({"target":"remote"})).await;
        assert_eq!(missing["ok"], false);
        assert_eq!(missing["error"], "Remote MCP origin is missing");
        let invalid = probe(json!({"target":"remote","remoteOrigin":"http://test.invalid"})).await;
        assert_eq!(invalid["error"], "remote_origin_must_be_https");

        cfg.enabled = false;
        store.save_mcp_settings("one", &cfg).unwrap();
        let disabled = probe(json!({"target":"local"})).await;
        assert_eq!(disabled["ok"], false);
        assert!(disabled["error"].as_str().unwrap().contains("未启用"));
    }
}
