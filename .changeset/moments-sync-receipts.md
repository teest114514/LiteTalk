---
"@agent-wechat/rust-crates": patch
---

Add a one-shot asynchronous Moments sync read with ordered raw receipts, primary like/comment action decoding, and conservative sync-key merging. Keep the Moments cursor independent of chat sync, preserve unknown commands and reference actions, and leave receipt persistence and cursor acknowledgement to the account host.
