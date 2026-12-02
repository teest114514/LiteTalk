---
"@agent-wechat/rust-crates": patch
---

Display Moments image previews, larger stills and local MP4 playback through
account-bound media slots. Keep source URLs private, enforce CDN/TLS/size checks,
and cancel transfers when the account or foreground permission ends. Clarify
that only the connected account's own comments can be deleted.

Order media admission with account sync before independent downloads, add bounded
pre-header connection failover, and show domain/stage diagnostics without signed
URLs or response bodies.

Support the regional video source and single nested media lists. Include session
platform/version and media sequence headers on CDN reads, and expose only a
numeric CDN failure code alongside existing safe diagnostics.

Bind SNS query/decode material to its exact preview or original source, decode
response-advertised ISAAC64 ranges, and reuse native WXGF still rendering. Resolve
shared Channels videos with fresh authenticated material rather than card URLs.

Keep account-scoped Moments history in the existing SQLite inbox, seal native
source records with a Keychain key, merge conditional refreshes, and integrate
verified media with existing cache/kept storage and download activity. Add Photos
saving for Moments and labelled chat previews, composer attachment paste, exact
visible-row reads and an unread-count jump to latest. Do not infer deletion from
partial page absence or automatically retry uncertain operations.

Render shared articles as title/source cards instead of pictures, preserve
single-media aspect ratios, constrain thumbnails to their grid cells, and show
Channels source nicknames. Reuse scoped contact avatars, admit the two additional
exact Moments CDN names, and upgrade cached display metadata without clearing
retained history. Open only sanitized public article targets after confirmation.
