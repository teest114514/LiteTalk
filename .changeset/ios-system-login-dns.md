---
"@agent-wechat/rust-crates": patch
---

Remove the extra iOS login-domain allowlist and public-IP classification from bootstrap, saved-device restoration and authenticated regional reconnects. Use operating-system DNS routes, including VPN/Fake-IP addresses, while retaining protocol identity validation, bounded connections and account authorization.
