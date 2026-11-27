# Agent WeChat

English | [简体中文](README.zh-CN.md)

## 📌 近期架构变更与影响范围（按时间倒序）

> 每次功能、架构或上游同步变动均按日期时间倒序置顶记录，方便快速掌握对 **macOS 桌面端（Tauri）**、**前端 UI**、**本地原生 Rust 后端（`wx`）** 等各层的影响范围与构建要求。

### 2026-11-27 17:01 — 本地数据库/图片密钥就绪检测、独立图片密钥保存验真与 macOS 引导状态面板

#### 架构分层影响范围

| 架构层 | 影响程度 | 平台相关性 | 核心变化概要 |
| --- | --- | --- | --- |
| **原生 Rust 后端 — WCDB 密钥与媒体层（`wechat-wcdb-sync`）** | **高** | 主要面向 macOS 本机微信 4.x | 新增账号级独立图片密钥存储（`0600` `wcdb_image_key.json`）、只读逐库首屏覆盖率检测与 V4 Format 2 缩略图样本验真；解码优先使用本账号图片密钥并自动失效缓存 |
| **原生 Rust 后端 — HTTP API 与接口契约（`wechat-api`、`interfaces/http/`、`docs/`）** | **中** | 跨平台守护进程 | 新增 `GET /v1/accounts/{a}/wcdb-sync/keys/status`（只读元数据，不回显密钥）与 `PUT /v1/accounts/{a}/wcdb-sync/keys/image`（仅 `admin` 权限，保存并即时验真），同步更新 OpenAPI / 路由表 / API 文档 |
| **共享 SDK 与前端 UI 层（`packages/shared/`、`packages/client-ui/`）** | **高** | macOS 桌面 WebView + Web 端 | 新增 `getWcdbKeyReadiness` / `saveWcdbImageKey` 客户端方法；在 WCDB 面板落地四步实时引导清单、数据库/图片密钥双状态卡片、掩码式本地图片密钥保存与实时状态刷新 |
| **macOS 桌面客户端（Tauri Sidecar：`packages/desktop/src-tauri/`）** | **低-中** | macOS ARM64 | 已重编并同步最新 ARM64 Release 版 `wx 3.2.1` sidecar（无需新增 Tauri 原生 IPC 命令） |
| **OpenClaw 扩展 / npm CLI / 容器部署** | **无** | — | `packages/openclaw-extension`、`packages/cli`、`deploy/native` 均未改动 |

#### 各层具体改动与影响拆解

- **本地原生 Rust 后端（`packages/native-client-rust/crates/wechat-wcdb-sync/`、`wechat-api/`）**
  - **独立图片密钥存储与样本文验**（`src/image_key.rs`、`src/media.rs`）：新增 `accounts/<id>/agent/wcdb_image_key.json`（原子写入 + `0600` 权限校验 + 拒绝符号链接），V4 Format 2 图片解码优先读取本账号独立图片密钥、其次兼容 `~/.chatlog/chatlog.json`，导入 chatlog 配置时同步落地且不覆盖已有本地配置；保存新图片密钥后自动清理该账号 `media_cache`。
  - **只读密钥就绪与覆盖率检查**（`src/readiness.rs`、`src/keys.rs`、`src/lib.rs`、`src/store.rs`）：提供账号级目录白名单校验、逐库首屏 SQLCipher 4 校验统计（`verifiedDatabases / totalDatabases`）、V4 Format 2 缩略图样本探测与验真，以及下一步配置引导列表（全程只返回元数据，不泄露密钥明文）。
  - **HTTP 接口与文档**（`chatlog_routes.rs`、`http_route_table.rs`、`http_interface_tests.rs`、`interfaces/http/*`、`docs/src/content/docs/use/api.mdx`）：新增 `GET /v1/accounts/{a}/wcdb-sync/keys/status`（`read` 权限）与 `PUT /v1/accounts/{a}/wcdb-sync/keys/image`（`admin` 权限）。
- **共享 SDK 与前端 UI 层（`packages/shared/`、`packages/client-ui/`）**
  - **SDK 扩展**（`packages/shared/src/chatlog-extensions.ts`、`test/chatlog-extensions.test.mjs`）：补充 `WcdbKeyReadiness`、`WcdbDatabaseKeyState`、`WcdbImageKeyState` 类型及 `getWcdbKeyReadiness` / `saveWcdbImageKey` 方法。
  - **macOS 引导界面与实时状态指示**（`src/wcdb-sync-panel.tsx`、`src/wcdb-key-readiness.ts`、`src/wcdb-diff.css`、`locales/{en,zh-CN}.json`、`test/wcdb-key-readiness.test.mjs`）：在 WCDB 面板顶部展示四步进度清单（数据目录 → 数据库密钥覆盖率 → 图片密钥样本验真 → 后台实时同步）、数据库/图片密钥双状态卡片（彩色状态点、覆盖率进度条、缩略图样本检测提示、掩码输入框提交即清空）、可操作的下一步引导条，并随 SSE `wcdb.synced`、配置保存与手动「重新检测」实时刷新。
- **兼容性与构建要求**
  - **无数据库 Schema 迁移**，完全向后兼容现有本地账号与同步库；
  - 本机 ARM64 `wx 3.2.1` sidecar 已同步更新，打包 Mac 客户端时需随最新 `client-ui` 前端构建产物一起打入。

<details>
<summary><strong>2026-11-27 16:01 — 通话低延迟与流畅度优化、WCDB 同步/FTS5/速率、二进制视频 IPC、macOS 原生截图（<code>9e15c905</code>）</strong></summary>

- **macOS 桌面客户端（Tauri 外壳：`packages/desktop/src-tauri/`）**：通话音频预热与严格回收、并行 `AttachMedia`、设备切换移出 20ms 音频主循环、原始二进制视频帧 IPC 通道（`Channel<InvokeResponseBody::Raw>`）、帧节拍优化、新增 macOS 原生截图（`src/screenshot.rs`）、同步 ARM64 Release 版 `wx 3.2.1` sidecar。
- **前端 UI 层（`packages/client-ui/`、`packages/shared/`）**：对接二进制视频帧通道（带 JSON 降级）、移除预览弹窗重复 `refreshDevices()`、接入截图交互与 WCDB 同步状态/速率/差异展示。
- **本地原生 Rust 后端（`packages/native-client-rust/`）**：短链 `ShortLinkCache` 复用、`AppSession` 30 分钟缓存与冷启动 `AppAuth` 后置、主叫响铃期 UDP 中继预连接、CoreAudio 播放队列/重采样锁拆分、macOS VideoToolbox 硬件编码 + 单 FFmpeg 双输出 + 15 秒摄像头缓存 + 24fps 上限 + 双线程解码、WCDB 密钥/增量同步/FTS5/速率与 Profile 读取优化。

</details>

<details>
<summary><strong>2026-11-27 15:52 — 同步合并上游 origin/main 至 v3.2.1（<code>727d9cf6</code>）</strong></summary>

- **影响层**：原生 Rust 后端（`packages/native-client-rust/`）、依赖锁文件（`Cargo.lock`）、桌面端内嵌 `wx` sidecar。
- **主要变动**：无冲突合入上游 `v3.2.1`（`80704492`），包含入站视频 ARQ 重传（`#736`）、批量群刷新（`#737`）、运行时数据保留策略（`#730`）等底层改进，并重新编译同步 ARM64 `wx 3.2.1` sidecar。
- **未受影响**：本地自研扩展（WCDB 同步、通话优化、Chatlog/MCP）完整保留。

</details>

<details>
<summary><strong>2026-11-27 10:48 — 同步合并上游 origin/main 至 v3.2.0（<code>940393c6</code>）</strong></summary>

- **影响层**：原生 Rust 后端、前端 UI、桌面端与接口清单。
- **主要变动**：将本地 `dev` 分支同步至上游 `v3.2.0`（`10af95d8`）基线，对齐上游版本与依赖。

</details>

<details>
<summary><strong>2026-11-27 10:43 — 本地自研扩展基线归档（<code>06656dcf</code>）</strong></summary>

- **原生 Rust 后端（`wechat-wcdb-sync`、`wechat-api`、`wechat-core`、`wechat-store`）**：新增本地 WCDB 数据库解密与同步引擎、Chatlog 自动化路由、MCP 服务接口（`mcp.rs`）、定时推送与会话摘要（`push_summary.rs`），新增账号库迁移 `V016`~`V018` 并更新 `interfaces/`。
- **前端 UI 层（`packages/client-ui/`、`packages/shared/`）**：新增 WCDB 同步与差异面板、Chatlog 自动化面板、提及面板、联系人虚拟列表与快速多选器，更新中英文文案与类型定义。
- **桌面客户端（`packages/desktop/src-tauri/`）**：定制通知提示音逻辑（`notification_sound.rs`），移除桌面自动更新模块（`updates.rs` / `desktop-updates.tsx`）。

</details>

---

**An open source WeChat client for people and AI agents.**

Use an alternative WeChat desktop client, work from the terminal, or connect your
AI agent. Read your conversations, exchange media, and build your own tools on the
same API. Agent WeChat communicates directly with WeChat; its daemon does not
need the official app running.

[Get started](#get-started) · [Documentation](https://thisnick.github.io/agent-wechat/) · [OpenClaw](#openclaw) · [Downloads](https://github.com/thisnick/agent-wechat/releases)

## See it in action

https://github.com/user-attachments/assets/969f95ef-c17a-4e22-bda0-ec9e08af4ad3

[Watch the 93-second demo](https://www.youtube.com/watch?v=T5LgL4n1MOQ) ·
[Download the video](docs/public/demo/agent-wechat-demo.mp4)

One conversation with Nick Bot: a question from the phone, a voice reply, an image
request in the desktop client, and saving the result from the terminal. The
recording shows the build used for this demo; current setup and platform status
are linked below.

### A desktop interface

![Agent WeChat desktop showing an image reply from Nick Bot; other conversations are blurred](docs/public/demo/desktop.jpg)

### A WeChat voice call

https://github.com/user-attachments/assets/764bc53f-cea2-4b3e-99a1-34fdcb43ec09

## Get started

### Desktop app

1. Download the installer for your platform from [GitHub Releases](https://github.com/thisnick/agent-wechat/releases).
2. Choose **Use this device** to run a local hub, or **Connect to another hub**.
3. Add a WeChat profile and follow the sign-in instructions on your phone.

The app includes the chat interface, native hub, and `wx` CLI. See the
[desktop guide](https://thisnick.github.io/agent-wechat/setup/desktop/) for
installers, system requirements, connection keys, and networking. Desktop
packaging and installed-app acceptance vary by platform; check the
[platform status](RELEASING.md#platform-release-candidate-acceptance) and release notes for the build you use.

### Terminal and API

Install the native CLI with npm, then start its daemon:

```bash
npm install -g @agent-wechat/cli
wx --json version
wx serve
```

Allow the package's install script so it can download and verify the native
executable. [Installation alternatives](https://thisnick.github.io/agent-wechat/setup/install/)
include pnpm, standalone binaries, and Docker. Install FFmpeg and FFprobe on the
daemon host for voice/video preparation; the desktop app bundles them.

For an existing supported **WeChat for Linux** profile, close the official app,
back up its files, and run in a second terminal:

```bash
wx auth login --official
wx accounts list
wx chats list
wx messages list filehelper --limit 5
```

Keep the official app closed while the daemon uses that profile. To create a
separate profile instead, see [Connect your account](https://thisnick.github.io/agent-wechat/setup/connect/).
A new profile does not receive your complete old chat history. With several
accounts, select one using `--account ID_OR_ALIAS`.

Once connected, inspect a conversation and save an attachment:

```bash
wx contacts find Alice
wx messages list CHAT_ID --limit 20
wx messages media CHAT_ID MESSAGE_ID --output ./saved-image.jpg
```

See [CLI examples](https://thisnick.github.io/agent-wechat/use/cli/),
[API documentation](https://thisnick.github.io/agent-wechat/use/api/), and
[hosting options](https://thisnick.github.io/agent-wechat/setup/run/).

## WeChat features

| Area | What you can do |
| --- | --- |
| Conversations | Use DMs and groups; browse and search locally stored history; read unread counts and mark chats read. |
| Messages | Send and receive text, images, videos, files, and voice notes; receive images, videos, files, and stickers from WeCom (Enterprise WeChat) users, including in external groups; recall eligible own messages and display incoming recalls. |
| Images and video | Preview and download available quality variants, including original images/video; send compressed or full-resolution original images, and normal or original-quality video. |
| Voice notes | Play received notes, including notes longer than 60 seconds, and send audio as native voice notes. Longer audio can split into multiple notes; playback validation for longer notes remains incomplete. |
| Calls | Make and answer direct and group voice and video calls in the desktop app and with the [`wx calls` CLI](https://thisnick.github.io/agent-wechat/reference/calls/). The [OpenClaw plugin](https://thisnick.github.io/agent-wechat/openclaw/calling/) can make and answer voice calls after you enable calling in the plugin; it doesn't handle video. |
| Rich content | Read embedded quotes, link-card metadata, and forwarded conversations, including large ones that WeChat sends as a separate download. Forwarded bundles become text; their nested attachments remain placeholders. A large bundle that can't be downloaded shows as unavailable. |
| WeChat Channels | Receive Channels cards with their cover, publisher, description, and length, and download the post's video. |
| Stickers | Receive stickers, including animated originals. Save images, GIFs, and MOV/MP4 clips as custom stickers; reorder or remove Saved stickers; browse and add eligible free official packs and export a pack as GIFs; send stickers from Saved or added packs. Sends use GIF originals; paid packs are unsupported. |
| Mentions | Send real member mentions or mention everyone where permitted; inspect incoming mention metadata. |
| Contacts | Find people by WeChat ID, send and accept friend requests, and remove contacts while keeping your chat history. Set or clear your remark (private name) for a contact, and set per-contact privacy with Chats Only, Hide My Posts, and Hide Their Posts. |
| Contacts and groups | Find contacts/groups, search a group's members, read member lists and avatars, and refresh saved metadata. |
| Group management | Create/rename/leave groups, add/remove members, set your group display name, clear announcements, and mute notifications, subject to account permissions. Some profile updates remain partial. |
| Organization | Pin/unpin supported chats and mute/unmute ordinary contacts and groups. |
| Media storage | Configure per-account automatic downloads, save verified media, and inspect transfer progress and unavailable-media status. |
| Desktop | Conversation search and category filters, media views, quote navigation, mention picker, sticker picker, voice and video calls (camera preview, picture-in-picture, full-screen video), contact cards with remark and privacy editing, native file saving, tray behavior, and notifications, in English or Simplified Chinese. See platform acceptance status above. |
| Automation | Use the `wx` CLI or authenticated HTTP API; follow replayable events and inspect send/download jobs. |

Media availability depends on the received source, supported formats, and size
limits. Search covers stored history, not all remote history.
See [message types](https://thisnick.github.io/agent-wechat/how-it-works/message-types/),
[media](https://thisnick.github.io/agent-wechat/use/media/),
[stickers](https://thisnick.github.io/agent-wechat/use/stickers/),
[groups](https://thisnick.github.io/agent-wechat/use/groups/), and
[contacts and privacy](https://thisnick.github.io/agent-wechat/use/contacts/).

## Use your existing official profile

Agent WeChat can read and continue supported writes in an existing official
WeChat for Linux profile **in place**. It retains the account identity and uses
its stored conversations, contacts, groups, and media.

| Profile data | Read | Write |
| --- | --- | --- |
| Messages | Stored history and supported rich content | Newly received and accepted outgoing messages; supported recall updates |
| Contacts | Saved contacts, avatars, friend request history, and contact privacy settings | Supported sync updates, friend request records, contact removals, and remark and privacy changes |
| Groups | Details, rosters, names, and notification settings | Supported synchronized fields and group-operation results; some updates remain partial |
| Media | Supported cached images, video, files, and voice | Supported downloaded/sent cache files and associated resource records |
| Conversation state | Conversations, unread state, supported pin/mute settings | Supported read-state, pinning, and notification updates |
| Saved sign-in | Supported saved account/device information, when WeChat accepts it | Supported accepted sign-in and routing updates |

Offline profile commands can inspect supported stored history, contacts, groups,
and media without a daemon or network connection, using source-preserving
snapshots and the required keys.

Existing-profile compatibility targets recognized Linux layouts. Unknown files
are preserved and unsupported database layouts are refused. General official
search-index maintenance, arbitrary profile migration, and seamless switching
back to the official app are not established. Copy/import/export workflows remain
experimental. See the [native profile guide](packages/native-client-rust/README.md).

## OpenClaw

Connect an agent to WeChat with the `@agent-wechat/agent-wechat` plugin:

```bash
openclaw plugins install @agent-wechat/agent-wechat
```

Then follow [OpenClaw setup](https://thisnick.github.io/agent-wechat/openclaw/setup/)
to select the account, create a scoped token, and configure who the agent answers.
DMs and groups are disabled until configured. Replies use the connected account.

| Feature | Support |
| --- | --- |
| DMs and groups | Receive allowed messages and reply in the same WeChat thread. |
| Multimodal input | Images for compatible vision models; received files, videos, and voice notes as attachments, copied into sandboxed agents' workspaces; voice transcription through OpenClaw's configured runtime. |
| Multimodal output | Text, images, videos, files, stickers, and native voice notes. Ordinary audio can remain a file. |
| Group context and mentions | Per-group behavior, real @mention gating, permitted unmentioned messages as context, and outgoing member/everyone mentions. |
| Access policies | Separate DM/group policies, sender allowlists, and per-group overrides. |
| Current-chat tools | `wechat_history`, `wechat_search`, `wechat_message`, and `wechat_media` for stored history and verified attachment retrieval. |
| Optional archive access | `wechat_archive_*` tools can list/search/read all chats in the configured account when granted by agent tool policy. |
| Message actions | `wechat_recall`, quoted replies through `message.replyTo`, and link cards through `wechat_send_share`. |
| Stickers | The owner-only `wechat_stickers` tool lists, previews, saves, reorders, and removes Saved stickers; the message tool's `sticker` action sends a Saved sticker. Official packs are not exposed. |
| Login assistance | `wechat_login` can inspect status, show a login QR, wait for approval, disconnect, log out, or explicitly forget local authentication. |
| Group information | `wechat_group_info` provides owner/admin-authorized cached group/member reads. Group mutation tools are not exposed. |
| Read behavior | Mark chats read after inbound handling, after confirmed model dispatch, or never. This acts on the whole chat through its read boundary. |
| Hosting and recovery | External or plugin-managed daemon; retained event progress across restarts; uncertain sends reported for review rather than blindly resent. |

Default history/media tools stay within the current chat. Archive grants allow
account-wide reads, including from other channels, so grant them only to agents
that should have that access. Media understanding and generation depend on your
configured models and tools. See [agent tools](https://thisnick.github.io/agent-wechat/openclaw/tools/),
[access policies](https://thisnick.github.io/agent-wechat/openclaw/access/), and
[hosting modes](https://thisnick.github.io/agent-wechat/openclaw/modes/).

## How it works

```mermaid
flowchart LR
  Desktop[Desktop client] --> API[HTTP API and events]
  CLI[wx CLI] --> API
  Agents[OpenClaw and custom integrations] --> API
  subgraph Host[Your machine or server]
    API --> Daemon[Agent WeChat daemon]
    Daemon --> Profile[(WeChat profile: history, contacts, media)]
    Daemon --> Jobs[(Credentials, jobs, event log)]
  end
  Daemon <-->|WeChat protocol| WeChat[WeChat servers]
```

The Rust daemon handles accounts, synchronization, and media. Clients share an
authenticated API and event stream. Supported message/contact/group state lives
in the WeChat profile; the daemon keeps its credentials, pending work, and
recovery records separately. One writer owns each profile.

The same API used by the desktop app, CLI, and OpenClaw is available for your own
scripts, integrations, and clients. Read the
[architecture guide](https://thisnick.github.io/agent-wechat/how-it-works/architecture/)
for the component boundaries and storage model.

To work without the daemon, use the
[Rust libraries](https://thisnick.github.io/agent-wechat/reference/rust-libraries/)
for the protocol, profiles, and calls, published on crates.io. `wechat-protocol`
can be built without OpenSSL and for WebAssembly (`wasm32`).

Upgrading an older installation? Follow the [migration guide](https://thisnick.github.io/agent-wechat/setup/migrate/) and retain your profiles and backups.

## Explore and contribute

Try the client with synthetic accounts and media, without connecting to WeChat:

```bash
pnpm install --frozen-lockfile
pnpm client:dev
```

See the [client preview guide](packages/client-ui/README.md) and
[simulator guide](packages/native-client-rust/crates/wechat-simulator/README.md)
for prerequisites and scenario controls. To build and test changes, start with
[AGENTS.md](AGENTS.md) and the
[build guide](https://thisnick.github.io/agent-wechat/reference/build/).

The [demo assets and gallery source](docs/demo/gallery/README.md) include the
finished video, screenshots, synthetic visual fixtures, and image-generation
scripts. [Video edit sources](docs/demo/video/README.md) preserve the motion
titles, timing, and original instrumental; private raw recordings stay outside Git.

## License

Agent WeChat's original project code is licensed under the [MIT License](LICENSE).
Third-party components retain their existing licenses and notices; see the
[bundled notices](packages/cli/THIRD_PARTY_NOTICES.txt), component-specific notices,
and the [Inter font license](docs/demo/video/fonts/OFL.txt).
