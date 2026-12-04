---
"@agent-wechat/rust-crates": patch
---

Fix iPhone text drafts failing to queue after a conversation is deleted. Remove the port-specific Rust contact-card aliases in favor of the upstream contact-card methods; iPhone sends still check authorization before submission.
