---
"@agent-wechat/rust-crates": patch
---

Save reviewed mixed Favorites notes on admitted legacy WeChat routes. Send each original and thumbnail independently, require completion of every encrypted range, and confirm the cloud favorite by reading back the exact acknowledged declaration. Keep an uncertain attempt fenced against repeat uploads.

Rust callers pass the client, source, body and summary IDs and the creation timestamp together as `favorites::MixedNoteIdentity` to `UploadedMixedNote::bind`. The declaration, receipt checks and iOS bridge contract are unchanged.
