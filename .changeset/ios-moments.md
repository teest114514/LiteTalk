---
"@agent-wechat/rust-crates": minor
---

Add iPhone Moments UI and account-scoped native endpoints for timeline refresh,
paging, likes, ordinary comments, and removal of the current account's likes and
comments. Require confirmation, fresh object checks and a saved submission record
before a write; keep uncertain results locked instead of retrying automatically.
