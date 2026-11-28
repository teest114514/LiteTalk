---
"@agent-wechat/rust-crates": patch
---

Reserve bounded space for CDN thumbnail response fields separately from encrypted sticker bytes. Keep strict payload length and digest validation, and report oversized response bodies distinctly in copyable diagnostics.
