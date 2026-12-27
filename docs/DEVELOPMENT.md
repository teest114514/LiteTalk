# LiteTalk · 小而美

A standalone SwiftUI chat app for iPhone with a direct WeChat connection. It does not need a Mac, Hub or desktop service.

## Standalone Protocol & Extension Architecture

- **Upstream protocol-only dependencies**: `rust/Cargo.toml` depends directly on `https://github.com/thisnick/agent-wechat` (`4.18.0`, tag `v4.18.0`, rev `53ecaa9fcbc05cc6c19906b2dbaf2acdba24cbd9`) for `wechat-protocol`, `wechat-media`, and `wechat-calls` (with a minimal `[patch]` in `rust/patches/wechat-platform` adding `target_os = "ios"` cfg branches until upstream supports iOS targets).
- **Upstream first**: use the pinned library's public implementations, not copies of its desktop application. Extensions are for missing capabilities, iOS data projections and admission/receipt checks. Never retry a submitted write through a second implementation.
- **Decoupled iOS extension crates**:
  - `rust/crates/wechat-ext-rpc`: guarded short-link RPC; upstream MMTLS except for Mini Program and search routes not supported by the public transport
  - `rust/crates/wechat-ext-moments`: upstream page decoders, standard text/photo posts and media decryption; iOS pinned items, secondary cursors, platform reports, extended posts and scoped mobile CDN uploads
  - `rust/crates/wechat-ext-payments`: upstream transfers and explicit custom-key compatibility
  - Ordinary red packets use upstream wechat-protocol directly. Only an explicit tap can claim, after a fresh eligibility check. An uncertain write is never replayed: the bridge checks status read-only and iOS retains a protected fingerprint until settlement. Receipt paging is read-only. Verification prompts stay in WeChat. Offline fixtures do not verify live claims.
  - `rust/crates/wechat-ext-favorites`: upstream add/edit/delete including uploaded notes; retain iOS receipt checks, readback and exact ordered tag-name replacement. The bridge uses upstream APIs for tag-ID binding and catalog changes
  - `rust/crates/wechat-ext-compat`: upstream call, read-control, chat-history, sticker and WXGF parsers with iOS projections, endpoint restrictions, additional mobile formats, Group Notes and Pat rendering
  - `rust/crates/wechat-ext-miniprogram`: Mini Program packages, assets and runtime support
  - `rust/crates/protocol-bridge`: `xiaomei-protocol-bridge` C FFI static library for Xcode (`xm_*`)
- **Desktop `4.0.0` parity**: Pat (拍一拍, no unread/alert + 120s recall), Group Notes (接龙 `49/53` read & send), Channels contact cards (`49/50`), Upload notices (`49/74`, `49/131`) with `overwriteNewMsgId` in-place reconciliation, Shared stickers (`49/8`), and incoming DM avatar tap.

## Favorites

Open **收藏** while connected to sync text, webpages, photos, videos, short
videos, locations, files, notes and Channels cards. The first page also
requests storage usage; unavailable counters do not discard that page.
Search includes synchronized summaries, not the remote note body. Visible
thumbnail requests follow the preview/network policy. Opening an asset
re-reads its ID, sequence and content digest before selecting the original
or thumbnail. Swift never supplies a CDN key or file locator.

**＋ → 管理云端标签** renames or removes a tag across the current account.
**添加或移除云端标签** changes just the selected item, including creating a
new tag. The tag stream (selector 4) has a separate session-only cursor.
ID-only metadata is resolved through this stream for search and display,
never converted to an ordered replacement. A write checks the complete
catalog version and, for bindings, the exact item version and membership.
Readback is required even after a positive reply. Neither a missing reply
nor a reconnect triggers a repeat submission.

Use **＋ → 笔记** to arrange text, photos, videos and files, review them and
confirm once. The photo picker creates display copies; choose Files for
an original. Up to 30 attachments, 200 MiB each and 512 MiB of newly
selected originals are accepted. Reads are bounded separately: 2 MiB for
a note body, 25 MiB for an image and 200 MiB for a storage file/video.
Notes are parsed as inert content. Only reversible, account-owned notes
are editable. A true version conflict never overwrites the remote note;
the same live session can explicitly save a conflict copy for ten minutes.
A verified edit clears an older conflict for that account and note only.
The editor is not a persistent draft store.
Sharing also requires a complete preview of the selected note. A CDN
authentication refresh can resume an upload via the upstream client, not
repeat the registration or broaden the approved destinations.

Long-press eligible chat content for a reviewed cloud save. Text and link
copies omit their chat source; a photo, video or location retains the
confirmed source. For these original messages, a matching verified and
synced favorite offers only **更新时间** (upstream touch), with a separate
confirmation. It checks the original source and revision again, never
uploads the file or falls back to an add. An unresolved earlier save is
not eligible. Recalled and private messages are ineligible. A write
is journaled before submission and uncertain results are never resent
automatically. **本机收藏** remains a separate, text-and-link-only shelf.
A Favorites push only requests an incremental read in an open, idle
library. It does not resume a manually stopped sync or authorize a write.

## Session and media checks

- CGI 810 and Moments 214 merge into the account NewSync cursor. Commit
  only against the original cursor after the message page drain; the
  reliable WeCom contact stream (15031) has its own cursor. Enterprise room
  changes (403) and deferred lookups (404) are not account-removal evidence.
- Video previews in chat, Moments and Favorites use native range reads.
  A session shares bounded probes and a short-lived Channels ticket. A
  512 MiB full-download limit does not cap a Channels preview. Preview
  bytes are never exported as a verified full download.
- **阅读文章** uses a fixed isolated visitor on the authenticated Official
  Account page. Reading mode can show a selected picture or copy Markdown.
  This is not a desktop daemon or a separate unauthenticated article fetch.
- **待处理转账** reads local, account-scoped rows and their status updates.
  Opening it does not query a payment service or accept/refuse a transfer.
- A combined forward containing supported WeCom media requires explicit
  review before verified copies are uploaded to the WeChat CDN. A missing
  or unverified copy stops submission rather than substituting a placeholder.

## Moments device testing

In interactions, **全部已读** saves the local read boundary first and requests
one sync to WeChat. The screen distinguishes local-only and confirmed results.
Remote read markers clear only covered interactions; newer notices stay unread.

The **朋友圈** tab provides a timeline, refresh, load more, like, unlike, ordinary
comment, and delete-own-comment controls for the connected account. This feature
needs device and server acceptance testing; an offline encoding test does not
establish compatibility with a particular account or platform. Use only your own
test posts or posts whose publisher has agreed to the test.

1. Open the tab to read a first page. Pull down or tap refresh to reload it.
   The timeline and personal albums fetch the next page when the footer appears
   in the foreground, up to 500 posts. A failed read keeps the previous list;
   tap **重试加载更多动态** to retry, or refresh if the cursor stopped advancing.
   An empty page is not presented as proof that no older posts exist.
2. Select a post's like, unlike or comment control and confirm once. Comments
   are ordinary text, not replies or mentions. Unknown like state disables
   toggling until a later read supplies a usable state.
3. Delete only a comment authored by the connected account, using that
   comment's delete button and confirmation. The app rereads the exact object
   before every write and rechecks comment ownership before deletion.
4. **删除本人动态** is shown only for the connected account's own post. Confirm
   the selected post once. The host rereads it and checks ownership again before
   submitting. An accepted deletion keeps the local content and marks it
   **本人删除已获接受，本机内容保留**; it disables further mutations of that post.
   The acknowledgement is not an independent server readback. The label and
   retained content survive account-scoped archive restoration.

If a result is uncertain, the post stays locked, including after restarting the
app. Check the result in official WeChat before using **我已在微信核对结果…** to
unlock it. Unlocking never resends anything. Unresolved submissions contain only
operation identifiers and scope, not post or comment text; a storage failure
disables writes. The app now keeps a separate, account-scoped retained-history
collection in its existing SQLite inbox: cached posts are shown first and a
hash/cursor-based read merges updates without clearing absent posts. This is an
app retention feature, not a replacement for official server state. Source
material is sealed by the native host with an account/profile-scoped Keychain
key. A missing page entry, permission error or media 404 does not prove deletion;
automatic badges for other publishers' server-confirmed deletions are not implemented yet. The active
window is bounded to 500 posts; older stored rows are not erased. Switching
account or leaving the foreground invalidates pending native submissions.

The timeline shows publication dates to the second in the device's local time
(`yyyy-MM-dd HH:mm:ss`). Media use a three-column grid, initially limited to nine
items; **显示全部** creates and loads the remaining tiles, and **收起媒体** hides
them again. Open a tile and swipe left/right to browse the currently expanded
set. Only the selected full-size item is fetched; adjacent pager pages do not
start downloads. The save control is plain, without a material backdrop.

The compose toolbar opens a session-only editor. It supports share cards,
plain text, 1–9 pictures (with or without text), and a single video
(with or without text), with a native glass add-media button on iOS 26 and a
bordered fallback on older systems. Mixed picture-and-video posts in one entry
are explicitly rejected rather than downgraded. Long-press media to reorder or
remove it. **发表** validates the draft, asks for one-shot confirmation with
explicit visibility (including scoped audiences), records a no-retry entry in the
submission ledger before any network I/O, and submits through the native
`xm_session_publish_moment` / CGI 209 pipeline. When a fresh host platform
report (`wc_report`), SNS CDN RSA key, or video multi-spec config is unavailable
on the current build, the bridge fails closed before network submission and
preserves the draft. Accepted posts update the timeline and protected archive;
uncertain results keep the publish entry locked until manually verified in
official WeChat. The draft stays only for the current account/app session;
returning to the feed keeps it, but account changes or app termination clear it.

The app reserves a monotonically increasing per-account creation second
before upload. The local UUID tracks the attempt; the upstream composer
derives the wire client ID from the reserved second and post type. A lost
upload reply is not a refusal. Automatic reconciliation requires the exact
acknowledged post ID and publisher. A similar post or an empty timeline
never clears the lock. Without an ID, verify manually before unlocking.

For a photo article, enter the public article address and picture count,
then select exactly one cover photo. LiteApp shares use the standard card
builder. **分享收藏笔记** requires previewing a complete note from the same
account. The bridge re-reads the reviewed revision and builds its native
note card before publishing; attachments are part of the share.

Visible media tiles load image previews only. Tap a video to use its cached
copy or open a foreground stream. Adjacent pages do not start downloads.
Use **下载完整视频** for a verified copy before saving. The native host keeps source
URLs and signature parameters out of Swift, admits only supported Moments CDN
names, verifies HTTPS certificates, and refuses redirects and LAN/loopback
destinations. Known-CDN VPN Fake-IP routes use the same checks as sticker media.
HTTP locators are upgraded on the same host to HTTPS, never retried in plaintext.
Downloads run separately from account requests, so thumbnails do not queue ahead
of comments or likes. Each request remains bound to the account, snapshot and
foreground generation. Verified media use the existing account cache and download
activity journal; downloaded Moments copies are retained in the existing kept
media root by default. Storage settings still account for and can explicitly
clear these copies. Media-only fingerprints avoid redownloading after a like or
comment. Preview images and complete, playable videos offer Save to Photos. Chat picture
previews can save a labelled JPEG derivative without downloading the original;
animated previews save their first frame. Text supports system paste; the
composer's Paste button adds supported images/videos/files to the reviewed draft,
never sends them automatically.

JPEG, PNG, WebP and GIF stills are rendered as display JPEGs (first frame for
GIF). WXGF uses the existing bounded native HEVC still decoder. Image sources
are capped at 12 MiB and 32 megapixels; MP4s at 32 MiB. Unsupported hosts,
unknown encryption and oversized content show an error rather than opening an
unchecked URL. A video without a poster is downloaded only when tapped.

SNS media slots retain their separate preview/original source attributes in
native memory. Conditional source query parameters and response-advertised
ISAAC64 full-buffer or prefix decoding are applied before image/container checks.
Source URLs, tokens and keys are not serialized to Swift or diagnostic text.
Single-video Channels shares use the existing authenticated page, ticket and
fresh detail resolver on explicit open; a card URL is never used as a playback
credential. An empty outer media list does not hide a unique nested list;
quoted, ambiguous and unsupported shared objects are not selected.

Single images and videos keep their advertised aspect ratio, with a bounded
portrait/landscape preview; only multi-image grids use square crops. Shared
articles show a thumbnail, title and source rather than an isolated picture.
Opening a supported public WeChat article requires confirmation in the existing
external-link sheet. Only public article query fields are retained; login tokens
and fragments are not included. Channels shares show their received source
nickname and still resolve playback independently. Publisher rows reuse the
existing scoped contact-avatar cache when that capability is available.
Existing cached records are upgraded on the next conditional read without
clearing retained history or verified media.


Failure labels show only fixed stages, an HTTP status and integer CDN error when
available, and source domain names. They do not include full URLs, paths, signed
query parameters or server response text. Source admission is ordered with
account requests; a revocable, one-shot capability is consumed on the separate
download queue. One alternate already-validated address can be tried only after
a failed pre-header connection, never after certificate rejection, HTTP status
or body failure. Requests use the accepted session's platform/version and local
media sequence headers, without account cookies. Only the connected account's
own comments have a delete control. Device display/playback still needs checking
for the selected posts and supported media formats.

The Rust native adapter uses upstream QR, account-sync, and guarded text-send APIs. Its TCP driver
requires explicit host, port and address rules. The upstream HTTP layer does
not follow redirects, and the driver cannot silently connect outside the
rules. The adapter keeps accepted credentials in Rust and exposes no
credential-import path. On an iPhone, choose Add WeChat Account to display a QR without typing an account ID.
Preparation resolves only compiled service names, rejects
non-public addresses, and freezes one address per supported host. For the
two bootstrap hosts it follows the system resolver’s IPv4/IPv6 order. It
does not try alternate addresses. Expand **直连地址覆盖**
on the selected account’s page to see the saved address
family for login/sync and foreground reception, plus optional avatar,
sticker, WeCom, and Channels cover pins. This reads the validated configuration
only: it does not contact WeChat or check whether a pinned address is reachable.
For received stickers, iPhone Direct can resolve an exact supported WeChat CDN
name when it has no saved pin. There is no per-source confirmation. Legacy
HTTP sticker links first try HTTPS on the same host and path. If the connection
fails before a response, the app can try the original HTTP URL once. Both
routes accept the system resolver’s VPN Fake-IP for supported sticker hosts;
LAN addresses and redirects remain blocked. The original digest and length
are still checked.
If an admitted login/sync socket or supported HTTPS media connection cannot
connect, iPhone Direct re-resolves the same service name, checks every result,
and tries at most one different address within the operation deadline. DNS
rechecks are rate limited and successful replacements stay in the current
owner, not in the saved profile. This never repeats a submitted account
request or a media response that has started. The same TLS verification,
response budgets and media integrity checks still apply.
To distinguish a route problem from an authorization problem, disconnect and
choose **直连账号 → 检查直连地址**. After confirmation, the phone tries one
bounded TCP handshake per saved bootstrap address on the current network.
No application data is sent, no addresses are refreshed, and no login is
attempted. A reachable address does not prove WeChat will authorize the device.
Another device signed into WeChat scans and approves the QR. The Rust
protocol verifies the WeChat response and binds the accepted identity and
the same QR device to the new local account. Only then does the app save
the credentials and open its inbox. A duplicate scan does not replace a
local account. Reauthorizing an existing account still requires the exact
previous identity; a different account cannot overwrite its Keychain or
chat records. There is no running desktop service.
When the verified login response assigns a region, Phone Direct can pin the
exact long/short pair under the expected WeChat service domains. It validates
each DNS answer as public, uses only port 80 and the existing MMTLS identity
verification, and does not follow HTTP redirects or allow arbitrary targets.
Existing phone profiles need no reconfiguration. A saved login can resolve
the pair recorded with that exact account and device in Keychain; regional
IP pins last only for the current connection. Bundled profiles still use
their integrator-approved routes.
The QR page starts new polls only while visible and active and uses separate
scan and approval deadlines. Brief overlays and switching apps pause a
displayed non-LAN challenge requested on the phone in memory without resetting
its deadlines.
Returning to the page resumes the same unexpired attempt. Locking the device,
leaving the QR page, or terminating the app ends the attempt. LAN confirmation
still requires an active scene. The app defaults to up to three replacements
for expired, unscanned codes. The connection panel can reduce this to zero.
Normal polling is every two seconds; consecutive transient failures back off
for one through five seconds, capped at five until a successful observation.
This uses the existing Rust QR refresh path and preserves the authorized
installation and transport. It does not replace a scanned code, renew on an
unresolved connection failure, or retry a failed replacement. Expired codes
are hidden. After the other device approves, the explicit confirmation opens
Messages for a verified account once its local inbox is available; the first
message sync can continue there. A mismatched account never opens an inbox.
For phone-direct setup the error can show the verified account identifier
for the user to check and reconfigure manually. Leaving the QR page ends the
attempt.
If the last authorization step fails, Settings shows a short diagnostic code
for the failed stage. Report that code rather than the QR or the account ID.
The diagnostic does not retry authorization or approve new addresses.
If WeChat requires additional LAN confirmation, start a new QR attempt with
Allow LAN Confirmation enabled. Use a trusted Wi-Fi network, enter the
scanner's private IPv4 address, and check that it is on the iPhone's subnet.
Only a signed service challenge triggers the temporary LAN listener; it
binds this iPhone's Wi-Fi IPv4 address and responds once to the chosen peer,
for up to two minutes. The challenge token stays in Rust memory. The local
response is not approval; the app continues waiting for the separate
verified service result and the user's final confirmation.
In iPhone Direct Connection mode, each ordinary CDN transfer can use only
the public IPv4 addresses in its current authenticated WeChat CDN configuration.
Access is limited to the native CDN upload and download requests on port 443;
it does not add routes to account requests or other media, and no redirect is
followed. Integrator profiles still require their explicit CDN pins. Other
unlisted endpoints are refused; some media and calls may need configuration.
The manual Update WeChat Addresses action remains under Settings → Connection
→ Advanced Diagnostics for cases where automatic recovery cannot help. It resolves the
compiled names again, preserves the same account/device and original local
Keychain binding, and never automatically logs in. If either required name
cannot be resolved to an approved public address, the old configuration is
retained. Under Settings → Direct Accounts (直连账号), save up to eight
accounts on this iPhone and select one at a time. Disconnect before adding
or switching. The previously saved setup is retained as the first account.
Selection persists and only restores credentials bound to that exact
account. Accounts without valid saved credentials still require QR approval.
an unsubmitted draft for the previous account is discarded on switch.
Removing the selected setup clears only that account's saved authorization,
not its chat history or other accounts. If another setup remains, it is
selected without signing in.
Use the pencil next to an account to add a local label. The exact account
ID remains visible in the list and in the switch confirmation. A label
does not sign in, change the WeChat nickname, or replace the Keychain
binding, and is removed only with that local setup or when cleared.

A build provisioned by an authorized integrator can
include the trusted `XiaoeMeiAuthorizedProfile.json` resource to expose the
Authorized Connection screen. The screen requires explicit QR approval and
recipient confirmation, isolates its inbox from the demo data, and closes the
session on backgrounding except for an admitted system Picture in Picture
call. A bundled profile takes precedence; no arbitrary
profile or credential import from a file or URL is available in the app.

In an authorized build, the Messages and Contacts tabs stay on the
connection screen until the authorized account's local inbox is available.
They never switch to demonstration data when disconnected. Phone-direct
accounts restore a saved authorization automatically in the foreground;
integrator-provisioned builds still use Restore This Device explicitly.
After connecting, Settings → Authorized Connection shows the active WeChat
nickname if the existing authenticated contact lookup returns it for the
exact account. The account ID remains visible and is the fallback when a
nickname is unavailable. The nickname is only a display label for the
current connection, not a saved credential or a contact.

Chat rows, search and the directory show contact or room avatars when the
authorized build profile pins the advertised avatar host to a public HTTPS
endpoint. Group-member photos also require a current, complete membership
check and stay in foreground memory. Contact and room thumbnails are cached
per account in the iPhone's protected caches directory, up to 256 per account.
The app checks visible thumbnails for changes after 24 hours while connected
in the foreground. It keeps a usable cached thumbnail on temporary failure;
disk entries older than seven days are not read. Missing or unapproved images
show a placeholder.
Channels card covers are read only from the original synced post. iPhone
Direct Connection can use existing public pins for HTTPS covers advertised
on `finder.video.qq.com` and `wxapp.tc.qq.com`. Other cover hosts keep the
placeholder. Integrator builds may opt in through the optional
`channelsCoverHosts` array (up to
16 exact HTTPS hostnames, each with a matching public `:443` pin in
`endpoints`). Do not include account or attachment-service hosts. No DNS or
redirect fallback is used. Only small, verified still previews enter the
foreground memory cache for that exact source. A temporary failure is retried
once if the card remains visible; other failures keep the placeholder. Preparing or
updating the phone's addresses also resolves the supported `vweixinf.tc.qq.com`
sticker host; its existing numeric download-path restriction still applies.

Regular chats open on the latest 60 local messages or resume the last
reading position for the selected account and conversation. At the top,
Show Earlier Local Messages prepends another 60 already-synced rows without
fetching remote history. New messages follow the bottom only when it was
already nearby; Return to Latest is available while reading above it.
Search, quote and media jumps can reveal an earlier retained message.
Missing or recalled saved positions are not resumed. Search-only visits do
not overwrite a saved reading position.

Plain conversation notices appear centered in the timeline without a
sender bubble. They can be found by local message search, but do not
create unread messages or trigger forwarding. Recall, call and other
control packets are not presented as raw notice text.
Synced call history distinguishes voice, video and missed calls when supplied.
A missed-call indicator can count as unread; repeated records with the same
account-scoped call identity do not count twice. It can be searched but cannot place a
call, quote the record or trigger keyword forwarding.

Search from the Messages tab to find synced contacts, rooms, message excerpts,
and incoming friend requests together. Search runs against a local committed
snapshot in the background; results are discarded if the account or latest
snapshot changes. Switch scope without changing the inbox
filters; when a message category is active, it applies only to message hits.
For people and rooms, separate terms with spaces to match across the saved
remark, nickname, alias, room name, account ID, Pinyin or initials, saved tags
and contact description. Message excerpts still
match the phrase as entered.
Opening a message jumps to its exact position. For an exact WeChat ID, choose
online lookup and confirm it on the next screen; typing never uploads the query.
In Messages, use New Chat (新建聊天) to start a private conversation with an
already synced contact or jump to group creation and add-friend tools.
Choosing a contact opens its composer without sending.

In Messages, open File Transfer (文件传输助手) to send files or a note to
the active WeChat account's built-in `filehelper` conversation. It can
be opened before its first message and appears in the regular list once
there is activity. Use the existing attachment and recipient review to
send. Opening the chat does not create a contact, make a call or send
anything. It is not available in the offline demo.

A chat message containing just one HTTP or HTTPS address opens the same
destination review as a link card. Confirm the visible address before
handing it to iOS. The app does not load a preview automatically, and
mixed text remains non-tappable. Copy Original still copies the source text.

Messages → Search → Group Mentions lists mentions already projected into this phone's
inbox by the Rust bridge. Filter direct mentions or mentions of everyone, or
search group names, verified sender names and message excerpts. An item that
mentions both is shown once as a direct mention. Tapping an item locates its
exact original and marks that conversation read. Outgoing, recalled and
unavailable conversations are excluded. This does not import another app's
database or retrieve older server history.
Photos, files and cards can appear too, but only when the sync source
includes valid mention metadata. Use **补录本机提及** to recover missing group
mentions from original sync packets still kept with messages on this iPhone.
It does not read another app's database, infer mentions from typed text, fetch
history, or change read state or the sync cursor. Rows without their original
source cannot be recovered by this action.

Search group members by mixing their room name, nickname, saved contact
remark, alias, or ID. The same local search works in the @ picker, roster,
group call picker, and member management. In Group Mentions, local contact
names can help find a verified sender. Search labels never become the name sent in an @ mention.

Open Chat Files and Media from a conversation menu or its contact card.
Browse and filter images, videos (including Channels), files, links, voice
notes and stickers saved in that conversation. Images use an already
verified thumbnail when present; browsing never starts a download. Tap an
eligible item for its regular preview and explicit save options, or locate
the exact original. Previous and Next move among the loaded previewable
items. The shelf does not mark the conversation read.

Settings → Troubleshooting and Records → Local Tasks shows this phone's local send receipts and the current
connection's media downloads. Filter for sends that need attention, are waiting
to sync, or already appear in the conversation. A service receipt is not a
sync or read receipt. Once the exact sent message appears, the task opens that
message rather than its local placeholder. Download progress is not a verification receipt, and a completed
download does not imply a retained copy. Where the message is still accessible,
the task opens its exact position and marks that conversation read. Opening the task
center never sends, retries or downloads anything. Search sends by
recipient, kind or status, or paste an exact task ID to look it up across
all statuses. Long-press a send to inspect its local operation, protocol
client ID, confirmed server receipt and the same-conversation retry
links. Copying the local task ID is explicit, device-only and expires
after two minutes. Message contents are not indexed by task search.
Swipe a failed, cancelled or automatic-limit download and choose **重新获取**.
The review shows the conversation and the exact format that will be retried.
It starts only after you tap **开始重试**, and it cannot substitute another
version or use a recalled message or quote. A verified file can be saved
separately. For a free sticker pack with an unfinished acquisition, the app
uses the existing resumable download without acquiring the pack again.

The local send limit applies to 500 unsettled sends, including accepted sends
that do not yet match a message in their conversation. Confirmed sync,
cancelled queued sends, and rejected sends free capacity without deleting the
receipt or weakening duplicate protection. The inbox's separate storage
limits still apply.

Cancel a still-queued text send from its conversation or swipe its row in
Local Tasks. After confirmation the phone records it as cancelled and never
submits that operation. Cancellation sends no request. It cannot change
submitting, accepted or uncertain receipts; accepted messages have a separate
recall action.
Swipe a manually sent text or quote marked Not Submitted or Rejected and
choose **重试发送**. Review the exact recipient, old body, quote and mention
targets. The phone checks that the same references are still valid and
saves one new send attempt alongside the old receipt before any network
submission. It cannot retry that old receipt again. Uncertain results and
automated sends are not eligible.

For a definitively failed manual file with a saved source fingerprint, swipe
the task and choose **重试文件**. Select the original in Files. The phone checks
the name, length and SHA-256 against the old receipt before enabling the
confirmation. Selecting the file uploads a fresh copy to the same recipient
once, without retaining the selected file for later use.

A definitively failed manual image with a saved fingerprint offers **重试图片**
in Local Tasks. Reselect the same image from Photos or Files and confirm the
same recipient and quality. The phone checks the exact prepared JPEG and,
for original-quality sends, the full original JPEG before enabling Retry.
The journal keeps a fingerprint, not the image bytes; older receipts without
a fingerprint and uncertain results are not eligible.

A definitively failed manual video with a saved source fingerprint offers
**重试视频**. Reselect the original source in Photos or Files. Its exact
bytes and the original quality mode must match. The phone regenerates the
bounded playback copy using the same importer; encoded MP4 bytes need not
be identical across exports. Original quality still sends the verified full
source. Confirm the same recipient before starting a new attempt. No video
bytes are kept in the task journal, and uncertain results cannot be retried.

If a reserved large-file upload completes but cannot be read back before
message submission, the same connection can offer **校验旧上传并发送**.
The app reuses the native reservation and original send ID, checks the
downloaded byte count and digests, then makes the first final submission.
This does not select or upload the file again. The offer lasts up to five
minutes, allows at most two explicit readback retries, and is lost on
disconnect, credential renewal or app restart. The upload descriptor stays
in Rust memory; only the send state is saved. An uncertain final result
cannot be retried.

Settings → Troubleshooting and Records → Sync Activity shows the latest message sync, recall and confirmed
directory changes recorded on this phone. Its per-account journal retains the
latest 1,024 events in protected inbox storage, without copying message bodies
or media. Continue Reviewing replays the retained records after your last
explicitly marked page and reports when older unseen events have been pruned.
Reviewing events does not replay commands, trigger network calls or mark any
chat read. Events predating this version are not backfilled.

If this iPhone retained pending message records, Sync Activity can offer
**修复本机同步记录**. The current Rust decoder reads those records again
without fetching history, sending anything or advancing the sync cursor.
Recovered history does not create new unread alerts. Previously verified
read and recall controls can still update the local projection. Records the
decoder cannot handle remain stored; a save failure never reveals newly
recognized recalled text on screen.

Ordinary chat composer drafts retain text, the original quote ID, and
group mentions for the same account and conversation on this iPhone.
On narrow layouts or at accessibility text sizes, the composer gives the
text field its own full-width row. The photo, mention, and voice or send
controls remain below it. A saved draft is marked in the chat list.
Reopening a draft does not send
anything. A recalled quote or a changed mention permission still blocks its
send until you revise it. Adding a confirmed message to the outbox removes
the editor draft in the same protected write; a disk failure keeps the
draft and doesn't enqueue the send.

The app automatically syncs the directory inventory when connected in the
foreground, saves each page, and reconciles the full inventory after 24 hours.
The completion timestamp is stored with the account, including across restarts. Contact changes also use incoming
hints and a periodic fallback. Names are filled in small batches using the
same protocol. Contacts display their saved remark, then nickname, then
their exact account ID. Aliases are searchable but are not display fallbacks.
Entries with only an account ID remain eligible for automatic lookup, even
before a thread appears in the directory inventory. Visible rows and missing
batch results are checked individually. Manual refresh remains available.
When a committed sync announces a newer member version for a cached group,
old names stay visible but cannot authorize mentions or member invitations.
Both NewSync and ContactSync recognize commands 2 and 17 as sparse
contact updates. An existing peer may be queued for an exact lookup; an
unverified field never authorizes a send. Command 23 is retained without
execution. While connected in the foreground, each unresolved roster or
announcement version gets at most three automatic reads (5s then 10s backoff).
Failure counts and retry dates persist across restarts. A newer version or
verified refresh releases the hold. No edit is retried. Only a complete roster at that version or newer restores
membership controls. If the read fails, the group details can refresh it manually.
A newer group-detail version separately hides the cached announcement until
a scoped, read-only refresh verifies current membership and the announcement
version. The group management screen can show the current announcement and its
publication time when provided. Publishing or clearing an announcement requires fresh
management authorization and readback, not a cached read.

Phone-direct QR authorization saves the accepted credentials to an
app-private Keychain record scoped to this installation and exact account.
It requires a device passcode, is available only while unlocked, stays in
Rust, is not synced, and excludes desktop database secrets and raw auth
responses. When no live session is available, the unlocked foreground makes
one restore attempt with the selected account's saved credentials and opens
the inbox only after the service accepts them. A network failure keeps the
record for retry. An invalid record or confirmed rejection requires fresh
approval. Manual disconnect ends the live session, not the saved record,
and does not immediately reconnect. Forget explicitly removes local
credentials without erasing history or logging the live account out.
For an existing saved login, a user-requested QR can reuse the installation's
key-info after the account and device match. The Rust vault rechecks the old
record before exchange and replacement. Discovery and post-logout QR requests
start fresh. An explicit phone-direct login may continue to device approval,
then to QR if trust is rejected or the record is missing. Cancellation,
network errors and an unavailable Keychain do not trigger a new challenge.
Automatic foreground restoration never initiates approval or QR fallback.

Use Log Out of WeChat for a terminal account exit, separate from simply
disconnecting. The app saves a local no-restore record, stops reception and
clears the saved Keychain item before one guarded upstream logout request.
If Keychain deletion fails, no logout request is sent. A verified acceptance,
rejection and an unconfirmed response are displayed separately. Neither a
restart nor a network failure repeats the request. Past chats stay on the
iPhone; confirmation does not prove that other devices were revoked. Fresh
QR approval is required to save new credentials and clear the logout fence.

An authorized, foreground account starts one upstream long-link receiver.
Verified message notifications request a sync on the associated socket
from the last committed inbox cursor. A reconnect baseline, a live message
hint, and a contact change are independent events: a contact notification
does not trigger a message read or mask a simultaneous live message hint.
Baseline catch-up is quiet until the saved cursor is caught up.
Rust wakes Swift when the connection state or pending hints change. The
bridge coalesces repeated hints and revokes the wake subscription when the
foreground session ends. Swift no longer reads status on a one-second loop;
committing a sync updates the heartbeat cursor separately from hint delivery.
Manual and scheduled message reads use that socket when ready and fall back to the
authenticated short link otherwise. Authorization settings show the last
sync outcome code and transport, without including account or chat data.
User operations have priority,
and repeated hints merge into one pending read. When the notification link
drops, the app retries it in the foreground. After a verified connection
drops with a known usable network path, it can try once after 1–2 seconds.
Otherwise it uses 5–60-second exponential backoff with small jitter. A
rapidly flapping connection does not reset the one-shot retry. While the
long link is unavailable, a guarded short-link heartbeat checks the committed cursor and requests
message sync only when the reply signals pending messages. Successful backup
heartbeats follow the server's 5–30-second bounded interval; failures back off.
A healthy long link uses its own notifications and heartbeat, not a periodic
empty message fetch or a duplicate short-link heartbeat. Initial sync,
foreground catch-up, explicit refresh and committed continuation still run
without waiting for a new hint. A rejected notification link can keep using
the guarded short-link path.
If two long-link reads fail at the same position with a command, size or
projection error, one subsequent scheduled foreground read can use the
guarded short link with that same cursor. No passive fallback, automatic
login or cursor reset is involved. A later fetch failure can commit the
validated prefix and its continuation together. Rejected identities and
revoked sessions never authorize a partial commit. SYNC-ADD indicates an
undecodable message, SYNC-RECIPIENT an account boundary, SYNC-COUNT the
command cap and SYNC-SIZE the byte budget. SYNC-DECODE identifies Swift
decoding failures; diagnostics never include a message, account or cursor.

On restore, the iPhone checks the saved session with a heartbeat. If it needs
call authorization policy, the app prepares it with a guarded renewal before
starting the message long link. If preparation fails but another heartbeat
confirms that the session still works, messaging can continue. Calls without
the required policy are not submitted and do not renew an open message
session. If WeChat rejects the session and renewal also fails with an
authorization requirement, the phone keeps its device authorization and
offers confirmation on another signed-in device. It asks for a new QR only
when device authorization is missing, unreadable, or explicitly rejected.
Network errors, cancellation and expired confirmation requests do not clear
authorization. Authenticated reads that report a session rejection use the same recovery path as message sync.
The app never retries a possibly submitted write. After WeChat approves a QR
or a device confirmation, the app checks the account and opens it without a
second iPhone confirmation.
For an unlocked phone-direct account with an already-live socket, a normal
background transition does not close that socket. While iOS still executes
the app, the existing connection can use normal protocol keepalive, receive
hinted pages and post a generic local notification and unread badge if enabled.
There is no background account heartbeat, short-link fallback, reconnect
or execution extension. Picture in Picture keeps its separate call-only
permission. On return the app prefers the same, still-live connection to
catch up from the last committed cursor. If the socket is no longer usable,
it recovers on the foreground long/short links. Locking the device,
terminating the app, or an explicit sign-out
does not preserve this in-memory session; valid saved authorization can
restore it later, except after sign-out. If an account change or send is already
in progress, the app disconnects rather than risk replaying the action.

When more than eight pages are waiting, the iPhone saves each validated burst
with its cursor and continues from that checkpoint while connected in the
foreground. A failed burst leaves earlier saved progress intact. The
conversation list offers Continue Sync. Catch-up history does not trigger
message banners, forwarding, or automatic downloads.

SQLite checkpoint format v3 journals unprojected commands by digest, batch
generation and arrival order. A validated receive burst commits its messages,
pending records and received cursor together. Unsupported pending work no
longer has a total row or byte ceiling. The first successful write with
pending records migrates v1 inline archives and v2 digest references in the
same transaction. Older builds cannot read v3; do not downgrade a migrated
database. File-only legacy checkpoints still have an 8 MiB overflow limit.

Checkpoint v7 separates current membership and removal markers
(directory_identities), historical profiles (directory_profiles) and thread
settings with their observed mute state (directory_preferences). The first
successful write with any of these collections migrates them in the same
transaction as the checkpoint. Older builds cannot open v7. The directory
remains searchable in memory, but an unchanged profile is not written again
for each message. There is no cumulative 10,000-contact ceiling on SQLite.
Per-page input validation, the per-room membership limit and the bounds on
the old standalone file format remain in force.

Checkpoint v6 stores pending contact IDs in contact_pending and rosters in
directory_rosters, with a directory_members index for mutual-group lookups.
The first committed save of either collection migrates inline values with
the cursor. Older builds cannot open v6. The SQLite schema version is separate.
Opening the inbox loads pending IDs and room versions, not roster bodies.
One group still admits at most 10,000 members; the cumulative 20,000-member
limit and the 10,000-pending-lookup truncation no longer apply to SQLite.
ContactSync receipts now bind the complete upstream batch digest and original
wire index. A repeated batch cannot reapply a removal after membership was
restored. A partial receipt set fails closed. Older v5 projected receipts lack
the raw batch identity and are not treated as proof of an identical packet.

Checkpoint v5 stores ContactSync command packets separately in contact_archive
and event outcomes in contact_receipts. The first successful archive or receipt
write migrates inline records with the cursor. Older builds cannot read v5.
The 256-command / 256 KiB archive bounds now apply to a chunk, not an
entire ContactSync page. The wire decoder still limits the command count
to 10,000. Individual opaque records and the transport reply remain bounded.
The account database also commits synchronized Moments interaction changes
and their cursor together. The legacy interactions file is read only until
a database entry exists.

Upload completion replaces a matching notice in the same thread from the
same sender. Only confirmed replacements redirect recalls for 300 seconds.
The Rust projection records how many messages preceded each recall. A
later recall in the same page can reach the completed file; a preceding
recall or late notice cannot authorize that redirect. A recall retires
pending media in the same cursor transaction. Stored replacements retain
the notice's display time and ordering key and move the reading anchor;
the final server ID and packet timestamp still drive network operations.
Separately, the last 4,096 handled notice identities are retained across
restarts, scoped by account, thread, message ID and sender. A late duplicate
does not renew the recall deadline or increment the unread count.
The final file ID is used for download; its existing unread state is preserved.
Automatic media arrivals are scanned in indexed pages instead of dropping
tasks beyond 1,024. New arrivals use their actual enqueue time. One turn
per worker pool checks an indexed lane of due retries (including older
zero-timestamp queues). The queue upgrades on write. Retry counts and
deadlines are per transfer variant; a preview and its thumbnail fallback
share a plan, but the original is independent. Updates and cleanup compare
the row revision, so an older worker cannot erase a rescheduled job.
Network policy, foreground, budget and in-flight
checks still apply. This is separate from the bounded Sync Activity journal.
Queued text requests bind their operation, account, recipient, content,
quote and mentions to a SHA-256 digest. A mismatch stops submission; two
explicit sends of identical text remain separate operations.

Checkpoint v4 moves read state to the per-account SQLite table inbox_reads
on the first successful write with read state or a parked control. Migration,
unread counts, changed thread rows and checkpoint generation commit together.
Older builds cannot open a v4 checkpoint. There is no fixed thread-count
limit for read records; disk space and per-packet validation still apply.
The authenticated command digest (big-endian command type and original
payload) keys inbox_read_receipts in the same account database. Opcode,
peer category, cutoff and outcome commit with the effects and cursor. Only
the incoming batch's keys are queried. Missing, hidden and excluded results
are final too. A repeat cannot clear a newly created session or repeat a
Moments clear-all. Both archive paths restore the Moments cutoff or reset
before consuming the command. A pre-receipt archived exit without a
covering watermark is marked needs-review instead of clearing newer state.
No receipt authorizes an outbound request.

A send result must match the exact submitting operation and recipient.
On a generation conflict only its local receipt can retry, not the send.
Two local operations cannot claim one server message in a conversation.
A Moments sync action superseding a matching timeline entry preserves
read state and does not deliver a second banner.

Session entry and exit skip removed contacts, departed rooms and deleted
conversations, not merely folded or muted chats. The iOS bridge uses the
private wechat-core classifier data pinned at e53e1a0 (MIT): when upgrading,
compare both files in src/data with wechat-core/src/data and check its
contact_classification and sync_projection exclusions. Live and archived
partial entries (classified or aggregate) and exits preserve the raw packet
outside the retry window after local evaluation. The existing parked_exit
column also covers partial entries. Unknown controls remain recoverable.

The retry position is independent of the received cursor. After a successful
foreground drain, at most once per minute, a local worker retries one window
of AddMsg records (up to 32 commands and 512 KiB, also available manually).
A failed decode retains the original. Successful projections and removal
of their raw records commit together, without advancing the receive cursor,
sending read receipts or queueing downloads. Larger messages, unresolved
recalls, unknown controls and deletion records remain protected. Only
unsupported own-account controls 1, 35 and 44 are sampled (latest 32 per
kind, at most 30 days, pruned on write or next successful sync). SQLite
can reuse freed pages; this does not imply the database file shrinks.
Sync history shows pending count, payload bytes, last change and cumulative
control cleanup. Actual storage exhaustion still rolls back the transaction.

Each connected account uses an app-owned, protected SQLite inbox. The first
open validates and imports the previous JSON checkpoint without modifying it.
A message batch and its cursor commit in the same transaction. Later commits
write only new or changed message rows alongside the required account state.
At normal startup the app reads account state and conversation summaries
instead of decoding the full message history. A version-one SQLite database
gets an index built once, transactionally, on first open. Chat history reads
60 visible rows by a stable timestamp and message-key cursor. Older rows
load from SQLite when scrolling up. Receive batches prepare and commit on a serial worker for the account.
SQLite v3 adds a quote-reference index so recalls can resolve the exact original,
receipt, and quoting rows; read cutoffs resolve only relevant unread keys.
Global message search uses an app-private SQLite FTS5 index built in
resumable batches on first search. It indexes character positions so one-
and two-character queries work, rechecks candidates with localized matching,
and never loads the account history into memory. The index changes in the
same transaction as messages, visibility, recall and the sync cursor. If the
derived index cannot be built, search falls back to a bounded-memory scan.
Legacy counts-only unread state and certain explicit inbox tools can still
load full history on demand. Older builds cannot read the v4 database.

There is no fixed message count after migration. Local Storage reports the
database and retained migration copy separately. Once this version has opened
a migrated database, a missing database does not fall back to the stale JSON
cursor. If the device runs out of space, release space and retry. The app
does not evict old messages. Clearing downloads preserves known local copies
of sent media, but these copies are still caches, not a permanent backup.
An older app can only read the retained pre-migration checkpoint.

Settings → Message Notifications enables banners by default for an authorized
account. Only newly committed unread incoming messages from live reception are
eligible. Pull-to-refresh, initial sync, older catch-up messages, muted
conversations and the conversation currently being read do not produce
banners. A fresh message saved while the app is active can still alert when
the same read also fills a gap. A saved mute remains in effect until updated;
a pending mute change also suppresses the alert. The banner omits message
text, opens the exact original and marks that chat read, and is cleared
when the app leaves the foreground. Under **消息通知**, **复制最近提醒诊断**
copies only the build and latest reminder decision, not message content.
When the conversation's unmuted state has been confirmed recently, tap
**快速回复** to open a composer for the exact conversation. Type and tap Send in the same view,
where the recipient stays visible. This sends only plain text, never a quote,
and does not mark the original read. The two-minute review expires on leaving the
foreground or if the original or connection is no longer eligible. A
submission with an uncertain outcome is not repeated automatically.
A separate **消息提示音** switch is on by default and plays the same short
bundled chime as the desktop app. It
requires the iPhone app to be active and unlocked and an eligible banner
event; a call or call invitation takes precedence. The app drops duplicate
or tightly spaced chimes and never schedules one for later playback. It
uses system UI sound playback without changing the call audio session.

**主屏幕未读角标** is off by default. It asks for badge permission only and
shows the connected account's committed unread count, excluding muted and
unavailable conversations. It updates while the app is active and leaves the
last count on the icon while suspended; it does not receive background
messages. Opening the app without a connected account, switching accounts,
or turning off the option clears the badge.

The app does not add a screen-capture mask or cover its window for the
iPhone app switcher. The system app-switcher preview can therefore contain
visible chat content.

An authorized foreground account can recognize fresh direct voice and video
invitations and group call invitations from the Rust call decoder. The temporary banner is published only
after inbox sync commits. The incoming-call card keeps its contents and
dismiss target separate from answer, decline, or join. Larger accessibility
sizes and narrow action areas stack the action buttons.
A matching cancellation, expiry, or leaving the
foreground removes it. Hiding the banner does not send a rejection. An
independent **前台来电铃声** switch is off by default. While unlocked and
foregrounded, a newly presented direct call or a known group invitation
repeats the bundled ringtone about every 3.5 seconds as an iOS alert, with
vibration when allowed by the system. Answering, declining, hiding the card,
remote cancellation, expiry, or leaving the foreground stops further alerts.
A cue that already started can finish. Muted conversations, replayed or
expired invitations, cancellations in the same batch and invitations hidden
by another call do not start an alert. A supported
voice invitation can be declined only after explicit confirmation. The app
records a protected, installation-scoped no-retry marker before the Rust
callee state machine authenticates, acknowledges, and submits the rejection.
The call must still match the bound peer, account and foreground generation.
An unconfirmed result does not retry. Declining opens neither microphone nor camera.

An integrator's authorized build can supply `callRelayEndpoints`: an optional
list of up to 32 exact IP-and-port strings in the bundled profile. In iPhone
Direct Connection mode, the call automatically selects the first eligible
public relay offered by the authenticated, admitted room. No extra tap is
required. The exact address and port must match during media setup.
There is no DNS lookup, relay-address discovery outside the authenticated room
strategy, or fallback to another address after the single relay is selected.
Before a call, grant microphone permission in Authorized Connection. An
explicitly confirmed one-to-one voice answer uses the native Rust Join and
Opus media worker. The iPhone shows Connecting until the relay and device audio
are ready. Microphone audio is not transmitted until you turn it on in the call
bar. Hang Up stops local media and attempts one verified exit when the
foreground account is still current. Leaving the foreground stops local
media without promising that WeChat confirmed the exit.

Use the phone button in a known friend's chat or contact card to place a direct
voice call. Confirm the displayed contact; Rust rechecks the exact current
friendship before submitting one invitation. While waiting for the other person,
Cancel uses the original invitation. After verified admission, Hang Up uses
the joined-room exit. The device does not retry a potentially submitted call.
The same entry point can select a direct video call, and a supported video
invitation can be answered. The camera starts off. To send a local picture,
grant camera permission before the call, then use **Turn On Camera** on the
video panel after connecting. The local capture starts only after a verified
AV update, with a local preview. VideoToolbox encodes to the supported
H.264 or HEVC codec (legacy tier masks default to HEVC as on desktop); Rust owns packetization and the
approved relay. Turning off the camera revokes queued and delayed frames
before stopping the device. Audio still follows the explicit microphone control.
The Rust worker authenticates and reassembles the peer stream; the iPhone
displays it through Core Media and can wait for a fresh keyframe after a
packet loss. For a group call, the banner can open the exact group if it is
already in the account's inbox or directory. Choose **Join Voice** and confirm
to join an active invitation using the same relay selection and microphone
permission as direct calls. The phone mixes the active group's audio and
starts with the microphone muted and camera off. In a supported group chat,
use the phone button to select members by name and confirm a new voice call.
While connected, use **Invite Group Members** to invite more people to the
same call. The phone checks the selected members again before sending. A
reported invitation is not proof someone joined, and uncertain results are
not retried. Cancelling a new call uses its original invitation when nobody
has joined; otherwise leaving removes just this phone's membership. Start
or join in video mode to watch members who have turned on their cameras.
Tap a member's name to switch the displayed video. To share your own
picture, grant camera access before the call and turn on the camera in
the call panel. The camera opens after the AV change is confirmed; the
preview is local. Turning the camera off, leaving the call, or a codec
becoming incompatible stops outgoing video without unmuting the mic.
Use the expand or small-window button to switch a connected video call
between the top of the inbox, full-screen viewing, and a small window
inside the app. Returning to chat keeps the same call and device states.
Drag the small window by its title bar to move it away from the composer;
it snaps to either side and stays inside the visible area when the keyboard
or orientation changes. It remembers its position for the current call and
provides mute, hang-up, expand and dock controls.

For **system Picture in Picture**, open the call full screen after the other
person's video is visible, then tap **系统画中画**. On supported iPhones the
system window can keep that already-connected direct or group call visible
over other apps. It reuses the same Rust session, relay and call; it does not
invite anyone, add a server or keep message sync running in the background.
The microphone keeps its current mute setting. A camera already enabled
continues only if iOS supports multitasking camera access; an unsupported
or interrupted camera stops and is not restarted automatically. Use the
system window's return control to return to the same call. Closing the
window while still outside the app stops the local call; locking the phone
also stops it. Without an active system window, leaving the app still
stops calls. System behavior must be checked on a signed iPhone build.
Open **Call Participants** from the call controls to see joined and invited
members and their reported microphone and camera state. **Mute Playback**
silences what you hear without changing the microphone or system volume.
During a connected video call, expand **Video Diagnostics** in this panel
for local capture, encode, UDP send, and renderer submission counters.
Copying is optional and does not include account identifiers or call media.
A local send or renderer submission does not prove peer delivery or playback.

After authorizing an account, the Messages tab shows that account's inbox.
Categories can be combined with search, and each chip shows its unread
message count. An official or service account appears in its category only
when the authenticated contact record includes the subtype. Unknown accounts
and system conversations remain available under **All**.
Search also lists matching local messages. Tap a highlighted excerpt to open
that exact message. This does not fetch older history or mark the whole
conversation read; use **Back to Latest** to return to the current chat.

**Settings → Call Audio Check** plays two locally generated tones through the
Swift audio graph, using the same upstream Rust Opus codec as calls. It uses
neither the microphone nor the network. The duplex adapter converts device
PCM to 20 ms, 16 kHz mono frames and fences old capture across mute and stop.
Opus is linked statically;
its bundled build requires CMake, and its licenses ship in the app.

When the foreground long link reports contact changes, the app reads the
upstream ContactSync stream with an independent cursor. Before applying a
page, SQLite stages the entire validated projection in contact_inflight.
The recovery path checks the account, checkpoint generation, prior cursor,
part sequence, length and digest before any new lookup or page request.
While a handoff is outstanding, newer membership proofs also record the
affected identity and batch in contact_inflight_fences. Recovery skips
superseded effects for those identities only. Failed proofs roll back with
their fences, and consuming the handoff clears the fences in that commit.
Both streams apply directory events in wire order: removal cancels a queued
lookup, while a later hint can queue exact verification without restoring
membership. OpenIM tombstones retire notification observations together
with the corresponding thread preferences.
The final commit consumes that handoff with the receipts, exact-lookup queue,
archived commands and cursor. An interrupted or failed final commit leaves
the handoff intact. An already committed destination cannot move the cursor
backwards, even for a page containing only unsupported commands. NewSync
uses a separate receipt namespace for directory effects, keyed by batch
digest and original wire ordinal. A replay cannot delete a restored contact
or make a rejoined group disappear. Neither path replays a network edit.
Unknown contact commands are kept separate from the chat inbox. Sparse notifications cannot grant membership:
names and ordinary-contact preferences use a fresh lookup, and a removed
contact returns only after confirmed membership. Confirmed removal leaves
the chat history intact. Group labels can update for known groups; a change
notice cannot confirm room membership or reactivate a departed group. For known
rooms, the phone verifies membership before applying settings changed on another
device and can refresh a roster or announcement even on first use.

An authorized account has its own searchable directory. Switch between
groups, contacts, service accounts, and public accounts (**公众号**). Search looks only in the selected category. The app waits for
account type confirmation before listing a business account and keeps remark,
nickname, and account ID separate. Refresh loads a bounded number of pages at a time and can resume a saved contact and room
cursor. Contact details and room members are fetched only for selected,
known identities. A partial roster is labeled as such, and unrelated or
stale responses do not overwrite local records.

Use the @ button in a group composer to choose individual members. Selection
uses a complete room roster, the rendered body is saved with the account and
target IDs, and Rust verifies the relevant identities again before handing off
a live send. An incoming mention badge comes from direct message metadata,
not from text that looks like a mention. Member-bound incoming group quotes
use the same roster check. In a connected ordinary group, a fresh complete
roster can show **@所有人** to the owner or an administrator. Selecting it
replaces individual recipients and opens a separate confirmation naming the
group. Rust reads the group contact and roster again before transport
handoff; missing or conflicting permission stops the send without replacing
it with ordinary text.

From a chat, tap a photo, video, or playable Channels card to browse that
chat's synced media in order. Use the previous and next buttons or swipe
horizontally on a photo at fit-to-screen size. The locate button returns to
the exact message. Recalled and unsupported items are excluded. Browsing
does not fetch neighboring media; videos still require you to start playback
or download the selected copy yourself.

The same conversation attachment draft accepts photos, videos and files
together. Review the recipient and the exact order, remove items, or save
the edits without sending. Up to ten items are allowed per conversation;
drafts share a 64 MiB memory budget and a 512 MiB staging budget within
one account. They survive switching between conversations until the app
goes to the background or the connection closes, but are not written to
the inbox. When text is present, optionally include it in the same review.
The app queues the reviewed text with its existing quote and mention checks
before claiming the attachment draft, then waits for the text receipt
before sending any attachment. If queueing fails, neither draft is consumed.
If a receipt is unclear, the text remains in the outbox for review and the
unsent attachments stay in the current foreground draft.
A confirmed batch uses each item's existing Rust route and stops at the
first unconfirmed result.

In **聊天文件与媒体**, choose **多选** and then **查看媒体状态** to
inspect up to 40 messages without downloading anything. The view shows
which copies are offered, verified locally or unavailable.

Select up to ten photos in the system picker for a single reviewed batch,
in compressed or original mode. Review the recipient, remove any unwanted
items, and confirm. Each item uses the existing Rust send path and receives
its own outbox receipt in selection order. A rejected, cancelled or uncertain
item stops later sends. Nothing is retried automatically and unsent photo
bytes aren't restored after leaving the app.

Tap a picture for an on-demand, zoomable preview. The demo picture is generated
on the device. An authorized session uses the existing Rust media client and
approved network rules to fetch JPEG, PNG, GIF, WebP or supported WXGF variants. VideoToolbox
decodes one representative WXGF still on the iPhone; no FFmpeg, desktop host,
or export is needed for preview. This does not reproduce WXGF animation or alpha.
GIF and WebP animation use bounded, composited previews with pause and resume;
Reduce Motion shows the first frame until playback is explicitly requested.
Larger animations show a labeled still if they cannot fit the preview budget.
The request is tied to the original message and account. A recall blocks a
new download; the chat can still show an already verified local preview.
Previews are resized and stripped of metadata, not
exported to Photos. **下载原图** uses the upstream CDN or approved Enterprise
WeChat HTTPS route for advertised originals up to 25 MiB. An unannounced
length is shown as unknown; the app caps the stream and reports its actual
size only once verified. It checks the requested copy, completed transfer
length, message length and checksum when present, and file format before
offering **保存原图到「文件」**.
It does not recompress the export. JPEG, PNG, GIF, WebP and structurally
validated WXGF are retained as their respective file types. WXGF may not open
in the system viewer. No preview is substituted for an unavailable original.
Closing the panel, a recall, disconnect, or backgrounding clears private
download state; an explicit copy saved by the user stays in Files or Photos.

Save to Photos is available for verified JPEG/PNG originals and playable
MP4/MOV copies (including supported Channels video). It uses the same
temporary file as the Files export; no thumbnail is substituted or
download repeated. GIF, WebP and WXGF remain Files exports. The app asks
only for Photos add access, and the first system permission prompt does not
save the file; confirm again in the preview. Exported originals may retain
metadata and may sync through iCloud Photos if enabled.

In a connected account, **媒体下载** controls foreground automatic downloads.
Wi-Fi is the default for newly arriving eligible media, with a 2 MiB
per-item limit unless changed. On cellular, downloads are manual; saved
manual preferences are still honored. The app never scans the whole
inbox for downloads. In a chat, leave an older row on screen briefly to
fetch its eligible image preview, video poster or verified sticker.
For images, a visible row and a new arrival share one preview job. Prefer
the standard version and fall back to an eligible thumbnail within the
remaining budget. A verified preview or restored still clears stale preview
errors, not original-file failures. A failed preview can be retried from the
message without changing automatic download settings.
Busy preview slots are skipped before dequeue. A delayed worker cannot clear
a newer retry or completed variant: durable updates and cleanup compare
the account, message, job and prior progress together.
Historical video, voice, file and original-photo downloads remain manual.
Pending work is withdrawn if the row scrolls away before it starts.
New incoming messages may also fetch eligible files and original media
with a known size. An unannounced thumbnail
or CDN voice reserves at most 512 KiB; original photos without a size remain
manual.
The system path monitor gates automatic work and cancels it
when detecting a disallowed path. Low Data Mode prevents new automatic
transfers. Up to four workers download distinct items through the same Rust
verification as manual downloads. It reserves up to 64 MiB of payload per
connection and keeps up to 32 MiB of temporary media, including decoded
previews and voice samples. The panels reuse completed copies; switching to
the background clears the cache. Saving to Files is still a separate user action.
In Settings → 本机存储, a connected account can review local inbox size,
conversation and synced-message counts, temporary automatic downloads, and
on-device sticker pack copies. Each cleanup asks for confirmation and is
scoped to the current account. Inbox data, drafts, pending sends, saved
Files exports, and pack downloads awaiting reconciliation are kept.
Clearing temporary downloads does not reset the connection's media budget.
Storage rows report file size, allocated disk blocks, and file count separately.
An interrupted scan is marked partial. Allocated blocks are not the space that
would necessarily be freed by deleting the files.

Settings and the affected message show scoped automatic download activity.
Files, original photos and video show bytes staged when the length is known;
receiving the full length is labeled as verifying, not as a completed copy.
Recent failures and items skipped at the connection limit are distinguished.
A successful manual read clears the matching warning. Activity is temporary
and is removed when its source is recalled or the connection ends.

Use the photo button to choose one JPEG, PNG, or HEIF still from the system
picker. The review sheet shows the destination and a compressed preview
before sending. The Rust bridge builds JPEG variants without copying source
metadata, then uses the upstream CDN uploader and guarded image submit API.
The outbox stores only the recipient, operation, and status, not the selected
photo. No automatic chat resend follows an ambiguous image receipt. The
default build exercises the same confirm-and-record interface locally, without
uploading.

In a connected account, the attachment menu also offers **发送原图**. A still
JPEG supplied by Photos is sent byte for byte (at most 25 MiB minus 17 bytes,
32,768 pixels per edge, and 64 million pixels). It can retain capture time and
location; the review warns before sending. PNG and HEIF stills up to 16,777,216
pixels are instead converted to JPEG at their full resolution (orientation
applied) without copying source metadata. Only the original's size and SHA-256
join the account-scoped outbox record. The protected staging files are
temporary. The bridge verifies the original and both compressed CDN copies
before attempting one guarded image send.

Use the paperclip to select items from Files. Supported images and videos are
prepared as compressed media alongside ordinary attachments. In a connected
chat, choose Add Original Photos and Videos from Files to choose original
quality for the same mixed selection. It keeps JPEG and video source bytes;
PNG, HEIC, HEIF, GIF and WebP pictures convert to full-resolution JPEG.
Animated GIF and WebP become a still of the first frame, as shown in review.
Choose Add as Original Files to preserve the animation or send an unsupported
format unchanged as a file. An unreadable item leaves the existing draft
unchanged. Nothing uploads until you confirm the mixed review.

Use Paste Attachments to paste supported images, movies or documents with the
system Paste button, or drop them onto the composer where iOS supports
drag and drop. No clipboard content is read in the background. The source
app must provide the file itself; website links and copied paths are not
opened. For other formats and copied paths, select the actual item in Files.
The app stages the entire selection for review and does not submit it.

An ordinary file can be up to 16 MiB in the offline
demo, or up to 512 MiB in a connected account. You can select up to ten
files per batch, with a combined 512 MiB cap and at most 64 MiB of small
files in memory. Use Edit in the review to remove or reorder items. Each
item gets its own durable receipt, and an interrupted or uncertain item
stops later sends without retrying. Review each name, size, and
destination before sending. Larger files are copied to a private temporary
file and sent in chunks, with the native reservation route where needed.
The app reads the uploaded bytes back to verify their SHA-256 before the
final send. An uncertain reservation or send is not replayed.
File cards download supported ordinary CDN and WeCom attachments on request
and offer Save to Files only after checking the advertised size and checksum.
Received files use the upstream ordinary, large encrypted CDN, or WeCom
HTTPS range route (up to 512 MiB) and stream into a private temporary file. A
WeCom download needs an explicit approved public address for
`wwfile.work.weixin.qq.com:443`; large files require a server that honors range
requests. If an established CDN connection drops before a read completes,
the app retries that range once at the same approved address. This retry does
not apply to uploads or message sends. Signed download material is not handed
to the preview or exported.
The download
shows progress and can be cancelled. The system Files picker copies
verified files without loading them into memory or opening them.
Other attachment routes remain unsupported by this mobile flow.

In the paperclip menu, choose a video from Photos. The app prepares a
compressed MP4 and a poster for review; the video must be at most two minutes
and the compressed copy at most 16 MiB. An authorized session uses the upstream
Rust video uploader, verifies both uploaded copies, and sends only after that
check. Received cards offer verified standard and original copies up to
512 MiB through the existing video CDN, and supported WeCom standard video
over an explicitly approved HTTPS endpoint. **在线播放** requests bounded
ranges through the upstream protocol, never a card URL. Seeking shares an
in-memory page cache (4 MiB per player). A partial stream cannot be saved,
exported or counted as a verified file. If streaming fails, choose
**下载完整视频** explicitly. Downloads are written to a private temporary
file, with progress and cancellation. Checked MP4/MOV
containers can be saved using Files; playable streams can also be viewed
locally without external media references. The default build includes an
offline sample. In a connected chat, choose Send Original Video to include
the Photos picker's current representation, up to 512 MiB and two minutes,
in addition to the compressed playback copy and poster. The original is
copied to a protected file without editing the selected bytes and may retain
capture metadata. The existing Rust video CDN uploads it in chunks. All
three copies are read back and checked before a single message submission;
no original bytes or credentials are saved in the chat outbox. Both
compressed and original mode accept up to ten selected videos per batch.
Send regular attachments with the chat's Send button, or tap the attachment
draft to check sizes, reorder or remove items. The app still shows this
review for original photos and videos, which can carry capture metadata.
A batch can hold up to 512 MiB of originals (when selected) and 64 MiB of
compressed copies and posters. Each video uses its own existing send and
receipt. An interruption, rejection or uncertain result stops later sends;
no items are replayed automatically.

Tap the microphone in the composer, then tap Record. The app asks for
microphone access only at that point and stops after at most five minutes.
Review the recipient, listen to the full recording, and check the segment
count before sending. Recordings longer than 60 seconds are split into
balanced notes of up to 60 seconds. A protected outbox reserves the
whole plan before the first note and submits one at a time. Failed or
uncertain notes stop later submissions; nothing is replayed automatically.
In Local Tasks, a recent manual voice batch with an accepted prefix and
only definitively unsent or rejected remaining segments can offer
**续发语音**. Review the same recipient and the remaining segment count,
then explicitly confirm. The app compares the normalized audio against the
original fingerprints, keeps the old receipts, and sends only the remaining
segments. Any uncertain segment blocks continuation. The latest suitable
audio can be offered from foreground memory for up to three minutes; after
disconnect or restart, reselect the original audio from Files if available.
Nothing can recover an unsaved recording once that memory is gone.
The app encodes and decodes SILK with the existing Rust codec. Incoming
SILK notes up to five minutes are fetched only on request, with cancellation,
pause/resume, and seeking. Raw outgoing audio is not saved in the outbox,
and the default build includes an offline tone.

In a connected account, the voice playback panel offers **导出语音**.
Choose a decoded WAV copy or the original SILK stream. If you already
played the message, WAV can reuse that verified audio. SILK is never
replaced with WAV if the original cannot be obtained. After verification,
choose **保存语音到「文件」** to pick the destination. The app releases its
temporary copy on close, lock, disconnect or recall. Files you explicitly
export remain at the chosen destination and may sync through iCloud Drive.

In the same voice sheet, **导入音频** selects a local file (up to the
ordinary 25 MiB source limit). The app stages a private copy, converts
iOS-readable audio such as WAV, CAF, M4A/AAC or MP3 to 16 kHz mono, and
decodes SILK with the existing Rust codec. It does not silently trim clips
over five minutes. The selected file is not sent as an attachment; the
normalized audio goes through the same review and guarded voice-note
segmentation. Importing does not request microphone access.

Choose New Group Chat in the connected directory. Select 2–40 contacts,
optionally enter a name, and review the exact list before creating. Before
using the existing Rust create command the app checks that every selection
is still an ordinary friend. It will not submit a smaller list. A verified
creation appears in Chats even without any messages; actual membership is
shown separately. Pending or uncertain creations stay in the account's
local review list, and the same member list will not be submitted again.

In a connected ordinary group's details, choose Group Management to
rename it, add friends, or remove selected members. Removing members
requires a verified role and the current full member list. Each edit
shows the exact group and changes before submission. The app reads the
group again before writing and displays only names and membership read
from WeChat. If the result is unclear or partial, choose Check Result
to read the group again without repeating the edit. If a refreshed member
detail clears the group nickname, the phone uses the newly reported account
nickname or ID. An ID reported without its detail row keeps previously
verified names for display only. Partial results keep useful cached names
but do not confer full membership or reuse missing role evidence.

Group Management also shows the current announcement and lets you set or
clear your name just for that group. A verified owner or administrator can
publish a plain-text announcement or clear the current one after confirmation.
Leaving the group requires a separate confirmation. The app uses
the upstream leave sequence and preserves the chats already on this iPhone.
Sending to that group is disabled while the departure is unresolved and after
it is confirmed. Check Result reads state without repeating any leave command.
A confirmed removal in either sync stream also closes the known group to new
sends without deleting local history.

Open Chat Settings in a connected direct conversation or in a group's
details to read and change WeChat’s mute, pin and fold settings. Only muted
chats can be folded. Folding also unpins the chat; unmuting moves it back to
the main list. **折叠会话** follows its newest message, with a quiet dot instead
of a contribution to the main unread count. Search still covers these chats.
Changes are checked against a fresh read, not just an ack.

In Contacts, manage the tag catalog from **标签**, or open a contact to change
tags, star or block status. Replacing tags requires complete membership data.
WeCom contacts support reviewed friend requests and acceptance, contact edits,
removal and pin/mute/fold settings. Only explicit WeCom sync removal clears
membership. Check a pending change without resubmitting it.

Opening an authorized foreground chat marks the entire conversation read
locally, including messages outside the loaded history window. Arrivals while
the chat is open are read without scrolling. Private mode requires an
unlocked, paired conversation and keeps this action local. For a connected
ordinary direct or group chat, the app coalesces read notifications at the
latest saved boundary and waits for reception to finish before submitting.
The local read and unsent task commit together. An unsent task may resume
only in the same authorized foreground conversation at the same boundary.
Before network submission the app saves the operation ID and submitting
state. An interrupted submission becomes needs-review, never an automatic
retry. The conversation menu allows an explicit retry of a known-unsent task.
A generation conflict reloads the same account and retries only the local
transaction once. A stale result cannot replace a newer task.

Each thread stores the latest submission result and all IDs and results
at that same second. Server IDs are opaque: a different ID at the same
timestamp is a new boundary, while older timestamps cannot move the
watermark backward. Cross-device controls use the authenticated outer
timestamp inclusively and leave newer messages unread.

Choose Delete Contact in a contact's details to remove the friendship.
Confirm the exact account first. The app keeps the conversation and
its stored history. A confirmed removal hides the contact from the
directory; an unverified reply does not. Use Check Friend Status from
the old conversation to sync and read the relationship without retrying.

Choose Friend Permissions from an existing contact's details to change
Chats Only, Hide My Posts, or Hide Their Posts. Only changed choices are
submitted. The panel reads the exact contact again before and after the
change; partial or uncertain results cannot be replayed automatically.

Open a connected contact's details and choose Set Remark to edit or clear
the private remark. The app compares the current contact version again
before writing and changes the displayed name only after a verified
lookup. If the reply or lookup is incomplete, read the remark again to
check the result; the write is never automatically repeated.

New Friends in the connected directory shows synced incoming and outgoing
records. Filter by direction, search accounts or greetings, and tap a row
to read that person's history. Pull down to sync. A recent and current received
application can be accepted after confirmation, with optional privacy choices.
Opening a sent record is read-only; it does not mean the other person accepted.
An expired or superseded request cannot be accepted from its old card. This list
uses requests synced to this installation, not a desktop profile.
In a person's request details, choose **删除本机申请记录** and confirm the
number of records to remove. This deletes received and sent request history
for that person on this iPhone only. It neither rejects nor withdraws a
request, removes a contact, nor deletes chats. Replayed copies of the same
records stay hidden; new requests still appear. The app retains submission
receipts to prevent duplicate actions.

From the connected directory choose Add Friend, enter one WeChat ID, and
verify the account returned by WeChat. Lookup never sends an application.
The optional greeting and privacy choices are submitted only after a
separate confirmation. Local requests show what the service acknowledged;
a request is not a confirmed relationship. The app does not replay an
uncertain submission, even after restart.

To forward saved text, static location pins or ordinary webpage cards,
long-press a message and choose **转发消息**. Select up to 100 eligible messages from the current conversation window. Choose **逐条转发**
to send them individually or **合并转发** to make one chat-history card. A
separate forward can also send saved photos, videos, files and ordinary stickers.
After confirmation the app reads a verified copy (downloading it if needed) and
prepares it for the recipient. Photos use the original or standard image; the
app does not send a thumbnail or silently reduce an animation to its first frame.
Videos use a full original or standard copy within the usual iOS sending limits.
Combined cards use shareable media references instead. Private message envelopes
cannot be forwarded, even when private mode is off. If one item fails validation, the combined card
is not sent. A card includes sender identifiers and timestamps; the review shows which
messages and recipient you selected. An optional note is sent separately,
after the preceding items are accepted. If a send stops partway through,
check the destination conversation before starting another forward. The
app does not automatically replay uncertain sends. Private, recalled and
unsent messages cannot be selected.

For combined and saved chat histories, an accepted local preview is folded
into its outgoing sync echo only when the peer, server ID, title and history
digest agree. The bridge checks ordered and nested content using upstream
history equality. For hidden or clipped fields it requires an exact record
payload. Incomplete or legacy receipts without proof remain visible; no
message is resent. The receipt stores a digest, not another copy of the XML.

Received personal, official and customer-service contact cards can be forwarded
individually. Review the public card fields first. Forwarding never uses the
address book to look up a stranger or passes on a friend-request ticket.
WeCom cards are not forwarded. For a quoted reply, a separate forward sends
only the reply text. A combined card can also show the checked excerpt, name
and referenced message ID displayed at confirmation; it does not include a
quoted attachment's private download details. App messages marked not to be
forwarded remain readable but cannot be forwarded. Older links and quotes
without saved permission evidence are not offered for forwarding.

The forwarding review accepts up to 64 KiB of UTF-8 per text item or trailing
note, and up to 1,024 bytes for the combined title. This does not raise the
ordinary composer limit. Over-limit text is rejected rather than shortened.

The review can also show app text, music and video links, Mini Programs,
Channels posts and live cards, notes and group announcements. For an individual
send, iOS must have a complete representation of the public card it is about to
send. For example, a public Mini Program page can be shared, but a page with
private query parameters or a share ticket is not copied. Combining a note
includes its title and description, not the contents of the original note.
A music or video link with a private playback field can contribute its public
link to a combined record; it is not sent separately as if it were the original.
Forwarding does not download thumbnails or launch the app or link.
For the other upstream-approved app types that have no dedicated history item,
a simple public title or link can be included as text or a webpage in a combined
record. The review shows that representation explicitly. An unknown nonempty
payload, signed link, missing public content or forwarding restriction leaves
the card unsupported. The original opaque app action is never relayed.

A fully loaded chat history can itself be forwarded. Choose **逐条转发** to send
the history as a card, or **合并转发** to nest it within another history.
At confirmation, expand the record details to check links, locations, text
and source identifiers. Forwarding uses the checked record, not the original
attachment download request. An incomplete history, an unknown item or a
private download credential leaves the whole card read-only; a transcript
alone is not enough to reconstruct it.

Tap a forwarded-conversation card to read its messages in order. Nested
records remain readable as text, and their media stay as placeholders.
If the card needs a separate download, tap Load Record to use the connected
account. No link or attachment inside the transcript is opened. Loaded
records are stored with the chat when local storage is available. In the
foreground, large application cards can also expand automatically. The download
must match the same chat, message and advertised subtype; unsupported cards
remain placeholders. Unfinished voice notes wait for their final update, then
show an unavailable placeholder if that update does not arrive in time.

Choose Share Link from a conversation's paperclip menu to send a titled
web link with an optional description and thumbnail address. Check the
recipient and card in the preview before sending. Received link cards can
show titles, descriptions, and publishers without loading external content.
Tap a card to check the exact address before opening it outside the app.
Received contact cards (types 42 and 66) and static location cards expand
inline. Short videos (type 62) use the same verified media path as ordinary
videos; variants with unverified routes keep a placeholder and original
sync evidence. The shared parsers supply the contact ID or original coordinates.
Copy Coordinates keeps the numeric pair unchanged. Search Place passes
only the name and address; View Map Pin passes only the coordinates.
Confirm the handoff to Apple Maps (iOS 18.4 or later) or Google Maps on
older versions. The app never requests your current location or starts
navigation; the source coordinate system is unknown and a pin may be off.
Names and addresses remain searchable locally, and recall removes access.
Live location sharing is not supported, but the invitation text can appear
in the chat. Text shares, file upload notices, and plain-text group
announcements also appear without exposing underlying transport fields.
The Saved and Added lists refresh after a foreground connection or a verified
sticker-library change from another device. Sending animated stickers prefers
the existing long connection; the app uses the short connection only if no part
was handed off, and never repeats a send with an unknown result.

Ordinary and shared stickers display inline when their verified media is
available. GIF and animated WebP play only for visible rows, and Reduce
Motion shows the first frame. Shared stickers can show a verified CDN
thumbnail before (or instead of) the original. A thumbnail cannot be
saved as an original sticker. Enterprise WeChat originals use the same
approved HTTPS route and checks as other enterprise media. Failed original
downloads can try other approved URLs carried by the same authenticated
message, including encrypted candidates whose decoded length and digest
must still match the original. An approved thumbnail URL or a CDN thumbnail
can provide a separate still. A verified WXGF original can display a still
using the phone's supported decoder. None of these fallbacks read the Mac
WeChat database, relax host approval, or let a thumbnail be saved as an
original. The preview reports missing sources, download failures, failed
verification, and unsupported formats separately. It distinguishes an
unapproved source address from an expired one. Share cards can use one
unambiguous embedded emoji source when its identity agrees with the card.
If only a digest is announced, the phone can show a digest-verified bounded
still over an approved HTTPS address, but cannot save it as an original.
Already verified originals are cached by account and exact message in
protected iPhone storage for up to 14 days. A recall keeps available
local content in the conversation with a recall badge, but blocks new
downloads and removes the message from search. Settings can clear the cache. Mac-only sources cannot be
reconstructed without evidence on the phone. Automatic downloads
budget for all attempted candidates; manual previews can try the available
routes within their own per-transfer and time limits.
Unrecognized chat app messages show a placeholder while their retained sync
record remains eligible for a later local repair. This does not display sync
controls or read the Mac WeChat database.

Chats, inbox previews, quoted text and link cards display common WeChat
emoji aliases using the desktop client's shared catalog. URLs are left
literal. Long-press a text bubble and choose Copy Original to copy the
source rather than its rendering, to this device's clipboard for two
minutes. Searching, quoting and sending still use the original text.
Channels cards can show the publisher and post text. In a connected
account, tap a supported single-video card, then Stream Video or Download Full Video. The
existing Rust protocol resolves fresh playback material from the account;
addresses in the message itself are never opened. The authorized profile
must bind `finder.video.qq.com:443` to an approved public address.
After a complete download, playback and Save Video to Files use the same
checked MP4. Saving copies
it only to the destination chosen in Files, without downloading again.
The app does not hand credentials to the player. Save to Photos can copy
that same MP4 with a separate confirmation.
Channels responses are decoded piece by piece through the approved
Rust HTTPS transport. Rust verifies and stages the MP4 in a protected local
file; Swift receives only a receipt. Cache hits restore to a protected file
and recheck its length and digest without loading the whole movie into Swift.
The preview shows received bytes separately from
verification. Cancel Download, leaving the preview, a recalled source,
disconnecting or backgrounding stop the scoped transfer or discard the
temporary copy; files already exported are kept. Export requires a
verified, playable MP4. The Channels limit is 512 MiB. Other Channels
formats remain metadata-only.

In a connected conversation, long-press a message sent by this installation
and choose Recall. The command uses the confirmed recipient and preserved
send receipt. Read the result next to the message. An uncertain result can
be reconciled by syncing the conversation; it is never sent again
automatically. Messages sent from elsewhere may not have the local
identity the recall command requires.

Choose Sticker from a conversation's paperclip menu to preview and send a
built-in design or a GIF, PNG, or JPEG selected from Files. Drafts use the
same Rust validator as sending: up to 1 MiB, 512 pixels per side, 60 frames
and 12 million pixels across all frames. These send limits do not restrict
received sticker playback. Stickers use the existing sticker probe and
continuation protocol, not the photo protocol.
Received sticker cards open supported images from approved CDN endpoints;
the host, response size and digest are checked before rendering. The app
does not animate stickers when Reduce Motion is enabled.

Make a sticker from a selected photo, GIF, or video from Photos or Files.
Resize it or choose an animation segment; review the GIF before using it in
the conversation. Video sampling happens in AVFoundation, and the existing
Rust media code validates the GIF. Creating a preview does not upload
anything. Saving to a connected account is a separate confirmation that
uploads only the resulting GIF, not the source photo or video.

An authorized connection also opens Saved and sticker packs from the
composer. Save a verified received sticker from its preview; long-press a
Saved item to reorder or remove it. Browse the catalog in pages, inspect
pack details, and add or remove eligible free packs. Available originals
from Saved or added packs can be selected for the current conversation.
Paid or unsupported packs remain read-only. The app verifies membership
against a fresh server list and never replays an uncertain update. It does
not install the desktop profile. Eligible free packs can be explicitly
downloaded into a protected on-device cache.
In Settings → Appearance, choose System, Light or Dark. The preview uses
the same colors as a chat and contains only sample text. The choice applies
to this app on this device, across accounts, and follows iOS when set to
System. The chat palette also provides variants for Increased Contrast.

Choose **Settings → Language** to follow iOS, use Simplified Chinese, or use
English. The preference applies across accounts and updates app text and new
notifications. Change LiteTalk's language in iOS Settings to localize the Home
Screen name and system-provided UI. Message content, names, and IDs are not
translated. Message and incoming call sounds use iOS sound policy without
changing the call or media audio session. Banners and badges remain independent.


## Build

Install Xcode and the Rust version pinned in the repository’s
`rust-toolchain.toml` using Rustup, then add `aarch64-apple-ios`. For an
Apple Silicon simulator, also add `aarch64-apple-ios-sim`. The Xcode scripts
select that same Rustup toolchain for iOS and for host profile validation.
If you're reusing an isolated Rustup installation, set the Xcode build
setting `XM_RUST_BUILD_ROOT` to its root (containing `cargo/` and `rustup/`).
The scripts report missing tools and targets rather than installing them.

Open `XiaoeMei.xcodeproj` or run the following from this directory:

```sh
xcodebuild -project XiaoeMei.xcodeproj -scheme XiaoeMei \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
cargo test --locked --manifest-path ProtocolBridge/Cargo.toml
```

The local `CoreModules` package contains framework-free timeline and
receive/alert policies (`ChatCore`), SQLite connection and cache index code
(`ChatStorage`), and the Rust session and specialized operations
(`WeChatTransport`). Only `NativeWorkspace` installs or replaces the
account's connection and lease. The reception, notifications, directory,
calls and media extensions share that owner and use `NativeLink` to map
App types to typed transport operations; they do not touch the Rust
session pointer. The App still owns inbox-specific SQL and native
audio/video presentation. Do not let the core modules depend on App
views or link another copy of the Rust archive.

The four `TimelineFirstPage` / `TimelineScrollAndMemory` UI checks run only
in `OfflineUI`, with the separate offline bundle ID. They exercise the
real conversation and SQLite window code on 120,000 synthetic records.
The reference disables presentation-window trimming in the same binary;
it is not a measurement of the installed previous release. Media rows
use local no-source placeholders; no network access or real chat is needed.
Compare the five measured iterations per scenario on the same device
with snapshots and parallel testing disabled.

Run the isolated core checks with `swift test --package-path CoreModules`.
When compiling App-backed host checks directly with `swiftc`, build the
local package first and include its module directory and required static
archives as well as the existing host Rust archive.

For a private authorized device build, keep the integrator-supplied profile
outside the checkout. Pass its absolute path as the Xcode build setting
`XM_AUTHORIZED_PROFILE`; for example, append
`XM_AUTHORIZED_PROFILE="/absolute/private/path/profile.json"` to the build
command. The build checks the exact bytes using the same Rust configuration
parser as iOS before copying the resource into the app for signing. It does
not connect or sign in. Missing or invalid input to a requested authorized
build fails the build. Omit the setting for a standard build with on-device preparation; rebuilding in
the same directory removes a previously bundled profile.

The profile is not a credential file. Never include tokens, QR images,
accepted authorization data or Keychain material. Authorized bundles contain
the profile in readable form and should stay private. The default bundle
contains no account-specific data or resolved endpoint pins.

To run on a paired iPhone, choose your own team under Signing & Capabilities
and select the iPhone as the run destination in Xcode. Follow Apple's prompts
for provisioning and Developer Mode. For a live check, prepare the fixed route
on the phone or use a private authorized configuration, then explicitly approve
the QR flow. An unsigned build, DNS preparation or demo launch does not verify
WeChat login.

To smoke-test inbox navigation without WeChat, select an iOS Simulator or an
authorized test iPhone and run the XiaoeMei scheme’s
`OfflineInboxUITests/testOpensFixtureConversation`. The scheme’s Test action
uses the dedicated `OfflineUI` configuration. It installs as **小而美（离线验收）**
under `dev.agentwechat.xiaomei.offline-ui`, without replacing the ordinary
app. It always uses Rust sample
packets and an in-memory inbox, and rejects bundled authorized profiles.
Run and Archive still build the ordinary app. `build-for-testing` compiles
this configuration but does not install or run the test.

The macOS host checks exercise the Swift store against the real Rust bridge
without starting the iOS app or contacting the network:

```sh
# From the project root on macOS with the Xcode SwiftPM build system.
swift build --package-path CoreModules
cargo +1.93.1 build --locked --manifest-path rust/Cargo.toml -p xiaomei-protocol-bridge
prod="$(swift build --package-path CoreModules --show-bin-path)"
mod="$PWD/CoreModules/.build/out/Intermediates.noindex/GeneratedModuleMaps"
xcrun swiftc -whole-module-optimization -D XIAOMEI_INBOX_TESTS -swift-version 5 \
  -parse-as-library -I "$prod" -I "$mod" -Xcc -fmodule-map-file="$mod/CWeChatProtocol.modulemap" \
  -import-objc-header App/ProtocolBridge.h \
  App/AccountConnection.swift App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift \
  App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift \
  App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift \
  App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift \
  App/SQLiteInbox.swift App/PrivateMessageCodec.swift App/LocalConversationReader.swift App/LocalArchiveReader.swift \
  App/LocalMentionHistory.swift App/ChatDisplay.swift App/MomentsModel.swift App/FavoritesModel.swift \
  App/PrivateMessageVault.swift App/LocalPerformance.swift \
  Tests/MomentsChecks.swift -L "$prod" -lWeChatTransport -lChatStorage -lChatCore \
  -lsqlite3 -framework Security -framework SystemConfiguration -framework CoreFoundation \
  rust/target/debug/libxiaomei_protocol_bridge.a -o "$prod/MomentsChecks"
"$prod/MomentsChecks"
xcrun swiftc -parse-as-library App/FavoritesModel.swift Tests/CloudFavoritesChecks.swift \
  -o "$prod/CloudFavoritesChecks"
"$prod/CloudFavoritesChecks"
```

The following older examples use the pre-split `ProtocolBridge` layout;
use the `rust` workspace and current module flags above for this checkout.

```sh
cargo +1.93.1 build --locked --manifest-path ProtocolBridge/Cargo.toml
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/InboxChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/InboxChecks
ProtocolBridge/target/InboxChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/OutboxChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/OutboxChecks
ProtocolBridge/target/OutboxChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift App/NativeWorkspace.swift Tests/LiveBridgeChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/LiveBridgeChecks
ProtocolBridge/target/LiveBridgeChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/MessageProjectionChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/MessageProjectionChecks
ProtocolBridge/target/MessageProjectionChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/QuotedReplyChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/QuotedReplyChecks
ProtocolBridge/target/QuotedReplyChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/DirectoryChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/DirectoryChecks
ProtocolBridge/target/DirectoryChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/GroupMentionChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/GroupMentionChecks
ProtocolBridge/target/GroupMentionChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/PictureChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/PictureChecks
ProtocolBridge/target/PictureChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/AttachmentChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/AttachmentChecks
ProtocolBridge/target/AttachmentChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/VideoChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/VideoChecks
ProtocolBridge/target/VideoChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/VoiceChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/VoiceChecks
ProtocolBridge/target/VoiceChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerChecks
ProtocolBridge/target/StickerChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerLibraryChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerLibraryChecks
ProtocolBridge/target/StickerLibraryChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerPackCacheChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerPackCacheChecks
ProtocolBridge/target/StickerPackCacheChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/StickerMaker.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerMakerChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerMakerChecks
ProtocolBridge/target/StickerMakerChecks ../native-client-rust/crates/wechat-simulator/fixtures/sample.mp4
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ForwardedChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ForwardedChecks
ProtocolBridge/target/ForwardedChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/FriendChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/FriendChecks
ProtocolBridge/target/FriendChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/IncomingFriendChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/IncomingFriendChecks
ProtocolBridge/target/IncomingFriendChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactRemarkChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactRemarkChecks
ProtocolBridge/target/ContactRemarkChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactPrivacyChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactPrivacyChecks
ProtocolBridge/target/ContactPrivacyChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/AppAppearance.swift App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactRemovalChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactRemovalChecks
ProtocolBridge/target/ContactRemovalChecks
xcrun swiftc -swift-version 5 App/AppAppearance.swift App/AccountConnection.swift Tests/AccountChecks.swift \
  -o ProtocolBridge/target/AccountChecks
ProtocolBridge/target/AccountChecks
```

Real-device installation requires a development signing team. The fixture
adapter does not access official-app storage or implement live authentication,
message delivery, or background reception. Live picture downloads require an
authorized profile. Direct calling requires the additional relay allowlist and
is not verified against a live account. Group voice uses the same approval
and has not been verified against a live account either. The desktop CLI,
OpenClaw extension, and live synchronization with the official WeChat
database are intentionally out of scope for the iOS app.

Reading earlier messages does not prevent automatic reads or force a jump.
Use the latest-position button to return to the newest message. Sending also
returns the timeline to its latest position. Leaving a conversation or putting
the app in the background stops automatic reads until the chat is active again.
