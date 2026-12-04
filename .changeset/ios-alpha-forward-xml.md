---
"@agent-wechat/rust-crates": patch
---

Port the Alpha 3.10.0 protocol, call and media dependencies used by iOS. Combined forwards now encode the embedded record as escaped XML text, preserving nested records and the messages after them. CDN transfers can pipeline blocks and ranges. Interrupted uploads retry the current CDN request using Alpha’s bounded backoff; they do not resubmit a chat message. iOS contact sharing now uses Alpha’s contact-card XML builder and guarded typed send.
