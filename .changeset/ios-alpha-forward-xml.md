---
"@agent-wechat/rust-crates": patch
---

Port the Alpha 3.10.0 protocol, call and media dependencies used by iOS. Combined forwards now encode the embedded record as escaped XML text, preserving nested records and the messages after them. CDN transfers can pipeline blocks and ranges without replaying an interrupted upload.
