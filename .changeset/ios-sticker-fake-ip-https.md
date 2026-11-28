---
"@agent-wechat/rust-crates": patch
---

Allow iOS sticker downloads from existing HTTPS CDN sources to use system DNS answers in the 198.18.0.0/15 Fake-IP range, including on DNS retry. Preserve TLS and sticker digest verification and leave plaintext and other media policies unchanged.
