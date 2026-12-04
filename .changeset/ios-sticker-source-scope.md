---
"@agent-wechat/rust-crates": patch
---

Use the upstream host list and metadata decoding rules for standard sticker downloads. The iOS bridge explicitly opts into its additional CDN hosts and encrypted or WXGF source fields. Both paths still reject protocol endpoints. The legacy message encoder name remains available but is deprecated in favor of `typed_send_request_with_source`.
