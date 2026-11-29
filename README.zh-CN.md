# 小而美 · LiteTalk

[English](README.md) | 简体中文

<img src="packages/ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="小而美图标：双聊天气泡和字母 L">

**一款用 SwiftUI 开发、由 iPhone 直接连接微信的独立聊天客户端。** 不需要 Mac、Hub 或桌面服务常驻。本项目不是腾讯或微信的官方产品。

## 功能

- 用另一台已登录微信的设备扫码确认，在 iPhone 钥匙串保存本机授权。
- 收发消息、浏览通讯录、搜索本机聊天记录、下载和缓存媒体。聊天记录使用 SQLite，媒体文件单独缓存。
- 在支持的情况下使用语音或视频通话。消息提示音和来电铃声遵循系统静音设置，横幅和角标独立。
- 可在两台小而美设备间启用一对一私密会话。它使用小而美自己的加密文件格式，**不会改变普通微信消息的加密方式**。私密会话密钥仅限本机且不可恢复，请勿把本机记录作为唯一备份。
- 在「设置 → 语言」选择跟随系统、简体中文或 English。主屏幕名称由 iOS 的应用语言决定：中文为**小而美**，英文为 **LiteTalk**。

iOS 可能挂起后台应用。只有在系统仍允许小而美运行且原连接有效时，后台才可能收到消息；不保证锁屏后持续收信。其他设备里的聊天历史也不一定能从微信补拉。

## 在 Mac 上构建

1. 安装 Xcode 和 Rustup，使用 [`rust-toolchain.toml`](rust-toolchain.toml) 指定的 Rust 版本，并添加 `aarch64-apple-ios` 目标。
2. 打开 [`packages/ios/XiaoeMei.xcodeproj`](packages/ios/XiaoeMei.xcodeproj)，选中 **XiaoeMei** scheme，选择自己的签名团队和 iPhone。内部产品名和包标识保持不变，覆盖升级时保留本机数据。
3. 在设备上构建。标准构建不需要打包账号凭据；只想离线预览或测试时，可用 **OfflineUI** 测试配置。

[Rust 构建、签名与离线测试说明](packages/ios/README.md)。仓库保留桥接层需要的 Rust 源码；运行小而美不需要桌面端或服务端。

## 致谢

感谢直接上游 [teest114514/agent-wechat-alpha](https://github.com/teest114514/agent-wechat-alpha) 和原始上游 [thisnick/agent-wechat](https://github.com/thisnick/agent-wechat)，以及两边所有贡献者。小而美复用上游的 Rust 协议和媒体代码，也受益于上游客户端实现和持续修复。

[MIT 许可证](LICENSE)
