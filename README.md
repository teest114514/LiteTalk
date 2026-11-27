# Agent WeChat

English | [简体中文](README.zh-CN.md)

## 📌 近期架构变更与影响范围（按时间倒序）

> 每次功能、架构或上游同步变动均按日期时间倒序置顶记录，方便快速掌握对 **macOS 桌面端（Tauri）**、**前端 UI**、**本地原生 Rust 后端（`wx`）** 等各层的影响范围与构建要求。

### 2026-11-27 16:01 — 通话低延迟与流畅度优化、WCDB 同步/FTS5/速率、二进制视频 IPC、macOS 原生截图（`9e15c905`）

#### 架构分层影响范围

| 架构层 | 影响程度 | 平台相关性 | 核心变化概要 |
| --- | --- | --- | --- |
| **macOS 桌面客户端（Tauri 外壳：`packages/desktop/src-tauri/`）** | **高** | **macOS 强相关** | 音视频预热与设备异步切换、原始二进制视频帧 IPC、新增 macOS 原生截图、内嵌 `wx 3.2.1` ARM64 sidecar |
| **前端 UI 层（`packages/client-ui/`、`packages/shared/`）** | **中-高** | 桌面 WebView + Web 端 | 二进制视频帧接收（保留 JSON 降级）、移除弹窗重复设备枚举、截图入口、WCDB 同步面板与速率/差异展示 |
| **原生 Rust 后端 — 通话与协议层（`packages/native-client-rust/`）** | **高** | 跨平台（编解码针对 macOS 专项加速） | 短链 MMTLS 复用、`AppSession` 缓存与冷认证后置、响铃期 UDP 预连接、CoreAudio 播放锁拆分、macOS VideoToolbox 硬编 + 单 FFmpeg 双输出 |
| **原生 Rust 后端 — WCDB 同步与 API 层（`wechat-wcdb-sync`、`wechat-profile`、`wechat-api`）** | **中-高** | 主要面向 macOS 本机官方微信库 | WCDB 密钥提取、增量同步与 FTS5 索引/速率优化、Profile 读取增强、对应 HTTP 路由更新 |
| **OpenClaw 扩展 / npm CLI / 容器部署** | **无** | — | `packages/openclaw-extension`、`packages/cli`、`deploy/native` 均未改动 |

#### 各层具体改动与影响拆解

- **macOS 桌面客户端（Tauri 外壳：`packages/desktop/src-tauri/`）**
  - **通话桥接与音视频管线**（`src/calls.rs`、`src/transport.rs`）：拨号/接听/会议时预热音频设备并在取消/拒接/挂断/异常时严格回收；并行执行 `AttachMedia`，摄像头与音频设备切换移出 20ms 音频主循环；新增 `Channel<InvokeResponseBody::Raw>` 原始二进制视频帧通道；优化帧节拍（自视图 40ms、ACK 超时 80ms、2 帧在途）。
  - **macOS 原生截图**（`src/screenshot.rs`、`src/main.rs`、`src/config.rs`）：新增桌面端原生截图模块与桥接命令。
  - **内嵌 Sidecar**：已同步 ARM64 Release 版 `wx 3.2.1` 二进制。
- **前端 UI 层（`packages/client-ui/`、`packages/shared/`）**
  - **通话界面与传输**（`src/calls/desktop-transport.ts`、`src/calls/call-modals.tsx`）：接入 Tauri 二进制视频帧通道（带 JSON 回退兼容），移除预览弹窗重复的 `refreshDevices()` 调用。
  - **桌面桥接与同步面板**（`src/desktop.ts`、`src/desktop-ui.tsx`、`src/session.ts`、`src/main.tsx`、`src/wcdb-sync-panel.tsx`、`src/wcdb-diff.css`、`packages/shared/src/chatlog-extensions.ts`）：接入截图交互、完善 WCDB 同步状态/速率/差异展示及中英文文案。
- **本地原生 Rust 后端（`wx` 守护进程：`packages/native-client-rust/`）**
  - **拨号信令低延迟**（`wechat-protocol/src/account_operations.rs`、`wechat-protocol/src/calls/app_session.rs`、`wechat-calls/src/session*.rs`、`wechat-core/src/calls/native*.rs`）：`call_rpc_async` 复用 `ShortLinkCache`（省去每次拨号 2 次冗余 TCP + 3-RTT MMTLS 握手）；新增账号级 30 分钟 `AppSession` 缓存；直拨冷启动将 `AppAuth (7994)` 延后至发出 `voipilinkinvite (10342)` 之后；主叫响铃期提前建立 UDP 中继预连接（`PreconnectHandle`），交接等待窗由 250ms 提至 600ms；支持 `WX_CALL_TIMING=1` 脱敏耗时诊断日志。
  - **音视频采集/编解码/播放流畅度**（`wechat-audio/src/playback.rs`、`wechat-call-client/src/video.rs`、`wechat-calls/src/video_codec.rs`、`wechat-core/src/calls/native/media.rs`、`wechat-core/src/calls/service.rs`）：拆分播放队列与重采样器锁消除 CoreAudio 回调竞争；macOS 启用 VideoToolbox 硬件编码（支持软件回退及 `WX_CALL_SW_ENCODE=1`）、单 FFmpeg 双输出（省掉第二路 FFmpeg 自视图解码进程）、摄像头列表 15 秒 TTL 缓存、帧率上限由 15fps 提至 24fps；解码线程提至 2 并缩短丢帧后 IDR 等待与关键帧请求间隔。
  - **WCDB 同步、检索与 HTTP API**（`wechat-wcdb-sync/src/{keys,sync,store,lib}.rs`、`wechat-profile/src/reader.rs`、`wechat-api/src/chatlog_routes.rs`）：优化本地 WCDB 密钥发现、增量同步、FTS5 检索与速率统计，补充 Profile 读取与 HTTP 路由。
- **兼容性与构建要求**
  - 本次改动横跨 `wx` 后端 + Tauri 外壳 + `client-ui` 前端，打包新 Mac 客户端时三者需配套构建发布；
  - **无新增数据库 Schema 迁移**，升级安装兼容现有本地数据；macOS 专属优化均带条件编译或回退逻辑，不影响其他平台编译。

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
