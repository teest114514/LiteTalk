---
"@agent-wechat/rust-crates": patch
---

Migrate the iPhone inbox to protected per-account SQLite storage without changing the legacy checkpoint. Commit message changes and their cursor together, and replace the fixed history limit with disk usage and storage-full feedback.
