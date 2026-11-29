# LiteTalk · 小而美

English | [简体中文](README.zh-CN.md)

<img src="packages/ios/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png" width="112" alt="LiteTalk icon: an L in two overlapping chat bubbles">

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
2. Open [`packages/ios/XiaoeMei.xcodeproj`](packages/ios/XiaoeMei.xcodeproj), select the **XiaoeMei** scheme, and choose your development team and iPhone. The product and bundle identifier retain their internal names so that upgrades keep existing local data.
3. Build and run on the device. A standard build needs no bundled account credentials. To try the app without signing into WeChat, use the **OfflineUI** test configuration.

See the [iOS build and developer notes](packages/ios/README.md) for Rust targets, signing, and offline tests. The adjacent Rust crates are included to build the protocol bridge; desktop and server tooling are not required to run LiteTalk.

## Acknowledgments

Thanks to [teest114514/agent-wechat-alpha](https://github.com/teest114514/agent-wechat-alpha), LiteTalk's immediate upstream, and to [thisnick/agent-wechat](https://github.com/thisnick/agent-wechat), the original Agent WeChat project, for their protocol work, client implementations, and ongoing fixes. LiteTalk reuses their Rust protocol and media code. Thanks to the contributors to both projects.

[MIT license](LICENSE)
