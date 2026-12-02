---
"@agent-wechat/rust-crates": patch
---

Add a one-shot asynchronous operation for deleting a selected own Moments post, with raw-object ownership validation and the existing account/submission guards. Keep post deletion separate from comment deletion and unlike operations. Validated acknowledgements do not authorize removing retained local history or replaying uncertain requests.

Expose owned-post deletion in the iOS host with fresh-detail authorization and the existing no-retry intent ledger. Retain acknowledged content and its deletion-accepted label in the account archive; do not infer remote deletion from an absent feed row.
