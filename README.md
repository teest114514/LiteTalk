# LiteTalk · 小而美

English | [简体中文](README.zh-CN.md)

## Latest updates and impact

| iOS build | Changes | What it means for you |
| --- | --- | --- |
| **112 (2026-12-08)** | Standalone decoupled iOS repository & modular Rust extension crates, **built-in authenticated WeChat WebViewer** (`GetA8Key`), **chat timeline scrolling & memory optimization** (`UITableView` cell recycling + O(1) media caches), **music & Ting cards**, **Moments rich-type parsing & publishing**, plus **sticker & concurrent media download fixes**. | Clicking links or Official Account articles anywhere in Chat, Moments, Favorites, or Forwarded records now opens inside LiteTalk's authenticated WebViewer instead of an external browser, enabling in-page reading, liking, and commenting. |
| **2026-12-03** | Major feature update: **Favorites & Notes** (cloud sync/search/originals/note editing + local favorites/drafts), **Moments** (timeline, archive, media, interactions, publishing), **Chat & Payments** (Markdown/LaTeX rendering, Red Packets & Transfers, Pat, Contact Card picker, Forwarded media loading, 250 ms visible-read tracking), **Stickers & Contacts** (grid sticker library, opaque cursor fix, Contact Labels), and **Calls/Background/Alpha sync**. | See the full breakdown below. Most new cloud write flows (Favorites, Moments, Payments, Pat) and Silent Mode sounds still require on-device verification against a live WeChat account. |
| **111** | New icon, English and Simplified Chinese language options, and system-controlled message and incoming-call sounds. | Choose a language in **Settings → Language**. The Home Screen name follows the language assigned by iOS. Silent Mode controls sound, not banners or badges. |
| **110** | Restored the server-scheduled heartbeat on an existing connection while iOS still allows background execution. | The connection can keep receiving message hints without short-link polling. The app does not reconnect in the background, and delivery is not guaranteed after iOS suspends it. |
| **109** | Added a chat settings shortcut for switching modes and Face ID–authorized removal of local private chat data. | Removal deletes this device's private chat data and pairing credentials, then returns the chat to Standard mode. It does not remove the other person's copy. |

### Build 112 (2026-12-08) Detailed Changelog

- **Built-in Authenticated WeChat WebViewer (`GetA8Key` + `WKWebView`):**
  - Implemented `GetA8Key` authorization across all 5 verified CGI routes (`minor-geta8key`, `mp-geta8key`, `pay-geta8key`, `geta8key`, `3rd-geta8key`) with WeChat desktop user-agent, redirect header re-injection, and `WeixinJSBridge` fallback.
  - Set `WeChatWebViewerCore` as the default in-app web viewer across Chat, Moments, Local Favorites, Cloud Favorites, and Forwarded records — supporting Official Account article reading, liking, and commenting without jumping to an external browser.
- **Chat Scrolling & Memory Optimization:**
  - Replaced `ScrollView + LazyVStack` with cell-recycling `ConversationTimelineTableView` (`UITableView` + diffable data source + `UIHostingConfiguration` + height caching + prepend anchor preservation).
  - Isolated composer draft state and inline media slots, upgraded `AutomaticMediaCache` / `MediaStillCache` to O(1) eviction, added `DemoStore.exactUnread` fast-path, and moved avatar image decoding off the main thread (`preparingForDisplay()`).
- **Music Cards, Ting & Moments Rich Types:**
  - Added chat music card parsing and sending (subtype `3` and `76`), inline audio player, and artwork cache.
  - Expanded Moments rich-type parsing & publishing (`contentStyle` links, Official Account articles, Channels video/live, music, Ting, Mini Programs, and LiteApps).
- **Standalone Architecture & Bug Fixes:**
  - Extracted LiteTalk iOS into a standalone repository with modular Rust extension crates (`wechat-ext-rpc`, `wechat-ext-moments`, `wechat-ext-payments`, `wechat-ext-favorites`, `wechat-ext-compat`) pinned to upstream `thisnick/agent-wechat` `4.0.0`.
  - Fixed sticker library download failures, concurrent media download contention, media group rendering, and Moments like/status projection.

### 2026-12-03 Detailed Changelog

- **Favorites & Notes (Cloud & Local):**
  - Full account-scoped WeChat cloud Favorites sync (stop/resume cursor, loop guard), filtering by type/date/tags, classic note summary search, opt-in note body search (up to 12 synced notes per tap without persisting bodies), and batch metadata backfill.
  - On-demand verified original downloads for standalone images, videos, short videos, files, and SILK voice notes; ordered read-only viewing and direct-entry original downloads for cloud Favorite chat records.
  - Guarded cloud writes with readback/sync-proof verification and no-retry protection: create text/webpage favorites, save chat text/links/1-to-1 media originals to cloud Favorites, single and batch (2–10) deletion and tag appending, plus structured cloud note editing (paragraphs, inline links, checklists/dividers, PDFs, saved locations, and HEIC/MOV-to-JPEG/MP4 compatible media).
  - Independent device-only **Local Favorites** and **Local Note Drafts** (text, links, media, PDFs, checklists, dividers, saved locations) with upload-profile check and reviewed cloud note publishing.
- **Moments:**
  - New **Moments** tab with timeline browsing, pull-to-refresh, pagination, and Keychain-sealed SQLite retained history archive (500-post active window).
  - 9-grid and expandable media viewer with full-size image/MP4 playback, Save to Photos, WXGF/GIF/WebP rendering, ISAAC64 decoding, shared article confirmation, and Channels single-video resolution.
  - Like/unlike, ordinary comments, delete-own-comment, delete-own-post (retaining local copy with label), and session-only composer supporting plain text, 1–9 photos, or single video with visibility selection (**Private** / **Friends**) and no-retry submission locks.
- **Chat, Rich Content, Payments & Pat:**
  - Added Markdown (headings, lists, code blocks, tables, blockquotes) and LaTeX math formula rendering (`RichMessageContentView` / `MathFormulaView`).
  - Added Red Packet (receive/open/detail) and Transfer (query/accept/refund) protocol and UI panels with event-driven read-only payment status and signing key settings.
  - Added **Pat** (拍一拍) sending, parsing, and wiggle animation, plus a **Contact Card Picker** for sending friend contact cards.
  - Upgraded **Forwarded Chat Records** with inline avatars, thumbnails, full-image previews, and on-demand video/file original downloads.
  - Refined read-state tracking (messages mark locally read only after 250 ms onscreen visibility, with offscreen unread counts on the jump-to-latest button), added chat preview JPEG saving and system paste for media attachments.
- **Stickers & Contacts:**
  - Rebuilt the composer sticker picker into a tabbed grid asset panel for Saved stickers and added packs, with coalesced pack caching, local sticker file import, and Saved sticker reordering/removal/diagnostics.
  - Fixed Saved sticker pagination to accept opaque-only cursors.
  - Added a **Contact Labels** panel in Contacts.
- **Calls & Background:**
  - Added `processing` and `fetch` background modes with locked-screen background hint notices and low-power-aware keepalive handling.

<img src="App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="LiteTalk icon: an L in two overlapping chat bubbles">

**An independent SwiftUI chat client for iPhone that connects directly to WeChat.** It does not require a Mac, Hub, or desktop service to stay online. LiteTalk is not affiliated with or endorsed by WeChat or Tencent.

## What it does

- Sign in by scanning a QR code with another device already signed into WeChat. LiteTalk stores device authorization in the iPhone Keychain.
- Send and receive messages, browse contacts, search local chat history, and download or cache media. The inbox uses SQLite; cached media lives in the filesystem.
- Use voice and video calls where supported. Message sounds and incoming call rings follow iPhone Silent Mode; visual banners and badges have separate settings.
- Start an optional one-to-one private chat between LiteTalk devices. This is a LiteTalk-specific encrypted-file format, **not** a change to the encryption of ordinary WeChat messages. Keep a copy of anything important elsewhere; private keys are device-bound and not recoverable.
- Choose **Settings → Language → Follow System / 简体中文 / English**. The app's Home Screen name follows the language assigned by iOS: **LiteTalk** in English, **小而美** in Simplified Chinese.

iOS can suspend the app when it is not in use. LiteTalk may receive messages in the background while iOS lets it run and the existing connection remains available; it does not offer always-on background delivery. History available on another device is not necessarily available to import from WeChat.

## Build on a Mac

1. Install Xcode and Rustup; use the Rust version in [`rust-toolchain.toml`](rust-toolchain.toml) and add the `aarch64-apple-ios` target.
2. Open [`XiaoeMei.xcodeproj`](XiaoeMei.xcodeproj), select the **XiaoeMei** scheme, and choose your development team and iPhone. The product and bundle identifier retain their internal names so that upgrades keep existing local data.
3. Build and run on the device. A standard build needs no bundled account credentials. To try the app without signing into WeChat, use the **OfflineUI** test configuration.

See [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) for architecture notes, protocol extension crates, and offline tests.

## Acknowledgments

Thanks to [teest114514/agent-wechat-alpha](https://github.com/teest114514/agent-wechat-alpha), LiteTalk's immediate upstream, and to [thisnick/agent-wechat](https://github.com/thisnick/agent-wechat), the original Agent WeChat project, for their protocol work, client implementations, and ongoing fixes. LiteTalk reuses their Rust protocol and media code. Thanks to the contributors to both projects.

[MIT license](LICENSE)
