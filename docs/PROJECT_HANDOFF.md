# AgentWechat 项目交接与开发文档

> 更新时间：2026-11-26  
> 适用对象：接手本仓库继续开发的 AI 助手或开发者

---

## 1. 仓库与当前基线

- **主开发仓库**：`/Users/mac/Documents/wechat/agent-wechat`
- **参考仓库（只读）**：`/Users/mac/Documents/pub/chatlog_alpha-private`（用于对齐 `chatlog` 配置格式、WCDB 4.x 同步、MCP、关键词推送、定时总结等能力）
- **当前分支**：`dev`
- **上游基线**：已同步至 `origin/main` 的 `v3.1.1` / `crates-v3.1.1`（commit `590b9caf`）
- **当前工作区状态**：所有二次开发改动目前为**本地未提交状态**（41 个已修改/删除文件 + 21 个新增未跟踪文件）。继续开发前建议先根据需要做一次阶段性 `git commit` 或保持清晰分块提交。

---

## 2. 项目架构总览

本项目基于 Monorepo（`pnpm` + `turbo` + Rust Workspace + Tauri v2）：

```text
agent-wechat/
├── packages/
│   ├── native-client-rust/          # Rust 核心后端（编译产物为 wx sidecar）
│   │   └── crates/
│   │       ├── wechat-protocol/     # 微信协议层（登录、同步、CDN/TP 媒体、SILK 语音等）
│   │       ├── wechat-profile/      # 官方 profile 数据库读写
│   │       ├── wechat-store/        # 账号控制库 SQLite（含 V016/V017 扩展表）
│   │       ├── wechat-core/         # 核心业务逻辑（身份、同步投影、媒体、防撤回、推送与总结）
│   │       ├── wechat-api/          # Axum HTTP API + SSE + Streamable HTTP MCP Server
│   │       ├── wechat-wcdb-sync/    # [新增] macOS 原生微信 WCDB 4.x 解密、增量同步与差异比对
│   │       └── wx-native/           # CLI 与桌面端 sidecar 可执行文件 (`bin/wx`)
│   ├── shared/                      # TypeScript 共享类型与 API Client
│   │   └── src/chatlog-extensions.ts # [新增] WCDB/防撤回/@记录/MCP/推送/总结 前端 Client
│   ├── client-ui/                   # React + Vite 前端界面
│   ├── desktop/                     # Tauri v2 macOS 桌面壳
│   │   └── src-tauri/
│   │       ├── binaries/wx-aarch64-apple-darwin  # 打包/运行时调用的 Rust sidecar
│   │       └── src/
│   ├── cli/                         # Node CLI 启动器
│   └── openclaw-extension/          # OpenClaw 扩展
└── docs/
    └── PROJECT_HANDOFF.md           # 本文档
```

---

## 3. 本地二次开发功能与改动索引

### 3.1 macOS 原生微信 WCDB 4.x 实时同步与消息差异对比
将本机 macOS 原生微信（WCDB 4.x）消息库增量同步到独立的 `wcdb_sync.sqlite` 镜像，并与 `agent-wechat` 自身消息库做内存级实时差异比对。

- **新增 Rust Crate**：`packages/native-client-rust/crates/wechat-wcdb-sync/`
  - `keys.rs`：自动发现本机微信数据目录、读取 `~/.chatlog/` 及 `~/.chatlog/ai-takeover/config.json` 配置（含 WCDB 密钥、MCP 配置、关键词推送配置、DeepSeek `hy_memory_api_key` 与模型），支持 Frida 提取密钥。
  - `sync.rs`：按会话按需同步 `Msg_<md5>` 表与全量增量同步。
  - `store.rs`：`wcdb_sync.sqlite` 镜像存储与向后游标分页查询（`beforeTs` + `beforeLocalId`）。
  - `parser.rs`：原生微信 XML/消息解析（表情元数据、合并转发 `ForwardRecord`、图片/视频/文件/语音远程描述）。
  - `media.rs`：本地原生微信媒体缓存读取与语音读取。
- **后端路由与回退**：
  - `packages/native-client-rust/crates/wechat-api/src/chatlog_routes.rs`：
    - `GET /v1/accounts/{a}/threads/{thread}/wcdb-overlay`：按需同步当前会话并计算内存差异（`native_only` / `agent_only` / `matched` / `content_diff`）、返回撤回快照、表情覆盖层、合并转发记录，支持无限向上翻页。
    - `GET /v1/accounts/{a}/wcdb-sync/media`：优先读本地原生微信缓存，缺失时通过活跃 `wechat-protocol` 会话走 CDN / TP / Voice RPC 远程下载并缓存。
    - `GET /v1/accounts/{a}/wcdb-sync/sticker` 与 `GET /v1/accounts/{a}/messages/{id}/sticker-fallback`：多源表情拉取与解码代理。
- **前端组件**：
  - `packages/client-ui/src/wcdb-sync-panel.tsx`：WCDB 同步配置、一键导入 `chatlog`、手动同步与状态面板。
  - `packages/client-ui/src/wcdb-diff-helpers.tsx` & `wcdb-diff.css`：消息差异图例栏与背景高亮（浅蓝=仅原生微信库、浅黄=仅本项目库、浅紫=已撤回含原内容）、合并转发卡片 `ForwardRecordCard`、原生媒体气泡 `NativeMediaBubble`、撤回快照展示 `RecalledSnapshotBox`。
  - `packages/client-ui/src/main.tsx`：将 `state.messages` 与 `nativeOnlyMessages` 合并为 `mergedTimeline`，并支持双向历史分页加载。

### 3.2 防撤回原内容保留（Recalled Snapshots）
- **数据库迁移**：`packages/native-client-rust/crates/wechat-store/migrations/account/V016__chatlog_features.sql`（`recalled_snapshots` 表）。
- **核心逻辑**：`wechat-store/src/chatlog_features.rs`、`wechat-core/src/chatlog_features.rs`、`wechat-core/src/recalls.rs`、`wechat-core/src/sync_projection.rs`。
- **机制**：在撤回投影清除官方 profile 原始内容之前，本地留存原消息正文、引用、链接及媒体摘要，供聊天窗口展示，不破坏原有撤回协议逻辑。

### 3.3 群聊被 `@` 记录索引（Mentions）
- **数据库迁移**：`V016__chatlog_features.sql`（`mention_records` 表，区分 `direct` 与 `all`）。
- **前端面板**：`packages/client-ui/src/mentions-panel.tsx`（左侧导航栏入口），显示群聊和发送人的友好名称，支持按类型、群名、昵称、备注或正文搜索，并保留历史回填和原消息跳转。

### 3.4 本地与远程 MCP Server（Streamable HTTP `2025-06-18`）
- **实现文件**：`packages/native-client-rust/crates/wechat-api/src/mcp.rs`、`V017__push_and_summary.sql`（`mcp_settings` 表）。
- **挂载路径**：`POST / OPTIONS / GET /mcp`
- **鉴权与配置**：
  - 兼容原有 Owner / Scoped Bearer Token，同时支持每账号独立的 `local_token` 和 `remote_token`（常量时间比对）。
  - 支持远程 HTTPS Origin 绑定与 CORS 响应头。
  - 支持自动或手动导入 `~/.chatlog/mcp/` 与 `~/.chatlog/remote-access/` 配置。
- **前端**：本地和远程配置分开显示；各自可复制 Endpoint、Token 或客户端 JSON，并查看连接测试结果。测试本地配置不会打开 HTTP 套接字。
- **已暴露的 MCP 工具（12 个）**：
  - 只读（`read` scope）：`wechat_accounts`、`wechat_threads`、`wechat_messages`、`wechat_search_messages`、`wechat_mentions`、`wechat_recalled_snapshots`、`wechat_wcdb_sync_status`、`wechat_wcdb_sync_diffs`、`wechat_keyword_push_status`、`wechat_scheduled_summaries`
  - 写入（需开启 `writesEnabled` / `send` scope）：`wechat_send_text`、`wechat_scheduled_summary_run`

### 3.5 关键词消息推送与定时聊天总结
- **数据库迁移**：`V017__push_and_summary.sql`（`keyword_push_config`、`keyword_push_logs`、`summary_llm_config`、`scheduled_summary_rules`、`scheduled_summary_jobs`）。
- **核心逻辑**：`wechat-store/src/push_summary.rs`、`wechat-core/src/push_summary.rs`；`V018__summary_delivery_history.sql` 保留每位收件人的发送尝试。
- **前端面板**：`packages/client-ui/src/chatlog-automation-panel.tsx`（左侧导航栏「MCP / 关键词推送 / 定时总结」三合一弹窗）。关键词转发和总结规则共享会话选择器，支持备注、昵称、微信号和群名。总结面板支持测试模型、编辑规则、预览、测试发送，以及筛选、重发和清理历史。
- **DeepSeek 密钥导入**：`wechat-wcdb-sync/src/keys.rs` 会读取 `~/.chatlog/ai-takeover/config.json` 中的 `hy_memory_api_key` 与 `hy_memory.model`；前端 `chatlog-automation-panel.tsx` 通过检查 `res.importedApiKey` 准确反馈导入结果。

### 3.6 账号昵称自动更新、移除自动更新及近期 Bug 修复
1. **登录后自动显示昵称（无昵称显示 wxid）**：
   - `wechat-core/src/identity.rs`：新增 `profile_nickname` 与 `spawn_refresh_own_nickname`。
   - `wechat-core/src/runtime.rs`：账号状态接口返回 `ownNickname`。
   - `packages/client-ui/src/session.ts` & `main.tsx`：新增 `accountDisplayName`（优先级：`ownNickname -> ownUsername -> alias -> id`）。
2. **彻底移除桌面端自动更新**：
   - 已删除 `packages/desktop/src-tauri/src/updates.rs` 与 `packages/client-ui/src/desktop-updates.tsx`。
   - 已移除 `tauri-plugin-updater`、`semver`、`tauri.conf.json` 中的 `plugins.updater`、`DesktopUpdates` 组件、`support-prompt.tsx` 中无效的 `updates_status` 调用、对应 CSS 及中英文 i18n 文案、`webdriver.mjs` 中更新断言。
   - **重要兼容保留**：`packages/desktop/src-tauri/src/config.rs` 保留了 `automatic_updates: false` 与 `update_prereleases: None` 字段（仅反序列化兼容），防止旧版 `desktop.json` 因 `#[serde(deny_unknown_fields)]` 启动报错。
3. **表情切换会话偶发回退 `[动画表情]` 文本修复**：
   - `packages/client-ui/src/media.tsx`：`useFallbackSticker` 等待 `state.loaded || !!state.error` 后再触发回退。
   - `packages/client-ui/src/main.tsx`：切换会话时立即清空 `wcdbOverlay`，向 `<NativeStickerImage>` 传入 `threadId`/`serverId`，并增加 600ms 自动重试与点击重试。
4. **历史已发送图片回执反复弹出「已接收 · 正在加载消息…」修复**：
   - `packages/client-ui/src/media-outbox.ts`：新增 `isPendingMediaCommitted`、`reconcileMessages`、`markMessageCommitted`、`pruneIfProjected`，真实消息落库后永久从队列与本地存储删除回执；启动恢复或点击「检查状态」时自动核对服务端并清理已投影/已过期的历史回执。
   - `packages/client-ui/src/connection.ts`：将 `MediaOutbox` 与 `session` 消息更新及 `message.committed`/`message.updated` 事件绑定。
   - `packages/client-ui/src/media.tsx` & `main.tsx`：传入 `loading={state.loading}` 防止切换会话加载空窗期闪现旧卡片。
   - `packages/client-ui/test/media-outbox.test.mjs`：补充对应单元测试。
5. **macOS Keychain 凭证存储**：
   - `packages/desktop/src-tauri/src/credentials.rs` 保持上游原始实现（基于 `keyring` crate 使用 macOS Login Keychain），未改为本地明文文件。

---

## 4. 新增 HTTP API 速查表

均挂载于 `wechat-api`（`chatlog_routes.rs` 与 `mcp.rs`）：

| 类别 | 方法与路径 | 说明 |
| :--- | :--- | :--- |
| 群聊 @ 记录 | `GET /v1/accounts/{a}/mentions` | 查询群聊被 @ 记录 |
| 群聊 @ 记录 | `POST /v1/accounts/{a}/mentions/backfill` | 从 profile 回填历史 @ 记录 |
| 防撤回快照 | `GET /v1/accounts/{a}/recalls/snapshots` | 列出撤回原内容快照 |
| 防撤回快照 | `GET /v1/accounts/{a}/recalls/snapshots/{thread}/{server}` | 查询单条撤回快照 |
| WCDB 同步 | `GET /v1/accounts/{a}/wcdb-sync/discover` | 发现本机微信数据目录与 chatlog 配置 |
| WCDB 同步 | `GET /v1/accounts/{a}/wcdb-sync/status` | 获取 WCDB 同步状态（自动尝试导入 chatlog） |
| WCDB 同步 | `PUT /v1/accounts/{a}/wcdb-sync/config` | 手动保存 WCDB 同步配置 |
| WCDB 同步 | `POST /v1/accounts/{a}/wcdb-sync/import-chatlog` | 从 `~/.chatlog` 导入并可选立即同步 |
| WCDB 同步 | `POST /v1/accounts/{a}/wcdb-sync/extract-keys` | 通过 Frida 提取 macOS 微信密钥 |
| WCDB 同步 | `POST /v1/accounts/{a}/wcdb-sync/run` | 触发全量增量同步 |
| WCDB 同步 | `GET /v1/accounts/{a}/wcdb-sync/diffs` | 查询双库差异列表 |
| WCDB 覆盖层 | `GET /v1/accounts/{a}/threads/{thread}/wcdb-overlay` | 会话按需同步 + 内存差异 + 表情/转发/撤回覆盖层 |
| WCDB 媒体 | `GET /v1/accounts/{a}/wcdb-sync/media` | 原生媒体读取（本地缓存 + 协议远程下载回退） |
| WCDB 表情 | `GET /v1/accounts/{a}/wcdb-sync/sticker` | 原生表情代理与解码 |
| 表情回退 | `GET /v1/accounts/{a}/messages/{id}/sticker-fallback` | 单条消息表情 XML + WCDB 联合回退 |
| MCP 服务 | `POST / OPTIONS /mcp` | Streamable HTTP MCP 协议入口 |
| MCP 管理 | `GET / PUT /v1/accounts/{a}/mcp/settings` | 读取/更新本地与远程 MCP 配置及 Token |
| MCP 管理 | `POST /v1/accounts/{a}/mcp/test` | 测试本地或指定 HTTPS 入口（不调用写工具） |
| MCP 管理 | `POST /v1/accounts/{a}/mcp/import-chatlog` | 从 `~/.chatlog` 导入 MCP 配置 |
| 关键词推送 | `GET / PUT /v1/accounts/{a}/keyword-push/config` | 读取/更新关键词推送配置 |
| 关键词推送 | `POST /v1/accounts/{a}/keyword-push/import-chatlog` | 从 `~/.chatlog` 导入推送规则 |
| 关键词推送 | `POST /v1/accounts/{a}/keyword-push/test` | 发送推送测试 |
| 关键词推送 | `GET /v1/accounts/{a}/keyword-push/logs` | 查看推送日志 |
| 定时总结 | `GET /v1/accounts/{a}/scheduled-summaries` | 获取 LLM 配置、规则列表与任务历史 |
| 定时总结 | `PUT /v1/accounts/{a}/scheduled-summaries/llm` | 更新 LLM Provider / BaseURL / Model / API Key |
| 定时总结 | `POST /v1/accounts/{a}/scheduled-summaries/llm/test` | 测试模型连接，不发送聊天记录 |
| 定时总结 | `PUT /v1/accounts/{a}/scheduled-summaries/rules` | 新增或更新总结规则 |
| 定时总结 | `DELETE /v1/accounts/{a}/scheduled-summaries/rules/{id}` | 删除总结规则 |
| 定时总结 | `POST /v1/accounts/{a}/scheduled-summaries/rules/{id}/run` | 立即执行（预览或发送） |
| 定时总结 | `GET / DELETE /v1/accounts/{a}/scheduled-summaries/jobs` | 查询或按规则、发送状态清理历史（清理不使用关键词） |
| 定时总结 | `DELETE /v1/accounts/{a}/scheduled-summaries/jobs/{id}` | 删除单条历史及发送尝试 |
| 定时总结 | `POST /v1/accounts/{a}/scheduled-summaries/jobs/{id}/send` | 将已生成总结发送至规则收件人或指定目标，可标记为测试 |
| 定时总结 | `POST /v1/accounts/{a}/scheduled-summaries/import-chatlog` | 从 `~/.chatlog` 导入 DeepSeek API Key 与模型 |

---

## 5. 构建、测试与运行命令

### 5.1 Rust 后端构建与更新桌面端 Sidecar
**每次修改 Rust 后端（`wechat-core`、`wechat-api`、`wechat-store`、`wechat-wcdb-sync`、`wechat-protocol` 等）后，必须重新编译并覆盖桌面端 sidecar 二进制**：

```bash
cd /Users/mac/Documents/wechat/agent-wechat/packages/native-client-rust
cargo build --release -p wx-native --bin wx
cp target/release/wx ../desktop/src-tauri/binaries/wx-aarch64-apple-darwin
```

### 5.2 Rust 定向单元测试
```bash
cd /Users/mac/Documents/wechat/agent-wechat/packages/native-client-rust
# 测试 MCP 与 API
cargo test -p wechat-api mcp
# 测试 WCDB 同步与配置发现
cargo test -p wechat-wcdb-sync
# 测试存储层
cargo test -p wechat-store
```
> 注意：避免在受限沙箱环境里无过滤运行 `cargo test -p wechat-core --lib`（耗时较长且部分本地 socket 测试在沙箱内会因权限失败），建议始终使用定向测试过滤。

### 5.3 前端与 Shared 构建 / 测试
```bash
cd /Users/mac/Documents/wechat/agent-wechat
# 如修改了 packages/shared，先构建 shared
pnpm --filter @agent-wechat/shared build
# 构建前端 UI
pnpm --filter @agent-wechat/client-ui build
# 前端开发热重载
pnpm client:dev
# 运行媒体发件箱单元测试
node --test packages/client-ui/test/media-outbox.test.mjs
```

### 5.4 桌面端（Tauri）开发与构建
```bash
cd /Users/mac/Documents/wechat/agent-wechat/packages/desktop
pnpm tauri dev    # 本地调试
pnpm tauri build  # 打包 macOS 应用
```

---

## 6. 交接注意事项与后续建议

1. **Phase 2 验证**：会话搜索、媒体发件箱单元测试和前端构建已通过。真实微信送达、远程 MCP 接入及模型服务仍需由接手人使用隔离账号和环境验证；“已提交”并不代表收件人已收到。
2. **Rust 后端已同步部署**：此前 DeepSeek 密钥导入修复后已重新编译并拷贝到 `packages/desktop/src-tauri/binaries/wx-aarch64-apple-darwin`。
3. **版本管理建议**：当前 `dev` 分支上所有自定义模块均未 commit，建议接手后先按功能模块拆分提交（例如：`wcdb-sync & diff`、`recalls & mentions`、`mcp & push & summary`、`desktop customization & bugfixes`），以便后续继续跟踪上游版本升级。
4. **桌面端配置兼容红线**：`packages/desktop/src-tauri/src/config.rs` 使用了 `#[serde(deny_unknown_fields)]`，切勿删除旧配置字段（如 `automatic_updates`、`update_prereleases`），否则老用户的 `desktop.json` 将无法解析。
