---
"@agent-wechat/rust-crates": patch
---

Use the upstream bounded backoff and endpoint policy for interrupted CDN reads, including parallel ranges. Cancellation still stops retries and does not replay chat messages.
