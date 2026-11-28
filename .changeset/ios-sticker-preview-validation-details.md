---
"@agent-wechat/rust-crates": patch
---

Treat a CDN substitution value of zero as the normal thumbnail and recognize advertised encrypted lengths only when they exactly match the thumbnail's padded length and the digest verifies. Keep original sticker checks unchanged and record a bounded, non-identifying diagnostic for thumbnail validation failures after HTTP 200.
