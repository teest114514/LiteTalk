## 第 146 版

- **上游同步（`agent-wechat` v4.18.0）：**
  - 将 `rust/Cargo.toml`、`rust/Cargo.lock` 及底层协议依赖同步至上游 `thisnick/agent-wechat` 正式标签 `v4.18.0`（`53ecaa9fcbc05cc6c19906b2dbaf2acdba24cbd9`）。
  - 同步本地补丁 crate `rust/patches/wechat-platform` 至 `4.18.0`（补齐 `bind_tcp_exclusive` / `is_port_unavailable` 导出与 `network.rs` 三方合并，完整保留 iOS `cfg` 补丁及 `current_wifi_pair` / `scoped_wifi_pair`），并同步更新 `docs/DEVELOPMENT.md`。
- **24 小时超长通话与桌面端视频方向协商：**
  - 将 1v1 通话窗口 `DIRECT_CALL_WINDOW` 与群通话 `cutoff` 由 20 分钟提升至 24 小时，并在 1v1 通话（`call_voice.rs`）、群通话（`conference.rs`）及旧版 VoIP 来电（`legacy.rs`）分别启用 `DirectMediaHost::allow_legacy_wrap` / `LegacyRelayCipher::set_allow_sequence_wrap`。
  - 适配上游 `NegotiatedMedia.video_rotate_param` 桌面端正向视频方向协商（`Some(1)` 使用 `wire_code = 2`），并在 `call_voice.rs` 新增回环单元测试 `ios_call_video_uses_upright_wire_orientation_for_desktop_peer` 锁定两种方向码。
- **测试修复：**
  - 修复 `rust/crates/protocol-bridge/src/chat_migration.rs` 中既有测试编译错误（`MigrationCoordinator::new()` → `MigrationCoordinator::default()`）。

## Build 146

- **Upstream Sync (`agent-wechat` v4.18.0):**
  - Synced `rust/Cargo.toml`, `rust/Cargo.lock`, and protocol crates to upstream `thisnick/agent-wechat` release tag `v4.18.0` (`53ecaa9fcbc05cc6c19906b2dbaf2acdba24cbd9`).
  - Updated `rust/patches/wechat-platform` to `4.18.0` (exporting `bind_tcp_exclusive` / `is_port_unavailable` and three-way merging `network.rs` while preserving iOS `cfg` patches and `current_wifi_pair` / `scoped_wifi_pair`), and updated `docs/DEVELOPMENT.md`.
- **24-Hour Calls & Desktop Video Orientation Negotiation:**
  - Raised `DIRECT_CALL_WINDOW` and conference call `cutoff` from 20 minutes to 24 hours, and enabled `DirectMediaHost::allow_legacy_wrap` / `LegacyRelayCipher::set_allow_sequence_wrap` across direct (`call_voice.rs`), conference (`conference.rs`), and legacy VoIP (`legacy.rs`) call paths.
  - Adapted to upstream `NegotiatedMedia.video_rotate_param` desktop upright video orientation negotiation (`Some(1)` → `wire_code = 2`) and added loopback unit test `ios_call_video_uses_upright_wire_orientation_for_desktop_peer` with strict orientation assertions.
- **Test Fix:**
  - Fixed a pre-existing compile error in `rust/crates/protocol-bridge/src/chat_migration.rs` (`MigrationCoordinator::new()` → `MigrationCoordinator::default()`).
