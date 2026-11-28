# XiaoeMei · 小而美

A SwiftUI iOS app in the `dev2ios` worktree. The default build runs offline,
without a desktop sidecar or live login. The Rust static library uses the
adjacent upstream `wechat-protocol` crate, not a Swift reimplementation.
The app decodes synthetic sync pages in-process with the upstream Rust
decoder. The first launch shows six records. Pull to refresh for ten
new messages across two pages, including a quoted reply, a picture, a file,
a video, a voice note, a sticker, a shared contact and a static location,
plus one recall. Replayed messages should not appear twice. Tap the quote to locate its original
inside the same conversation. If it was recalled or isn't cached, the app
does not display the XML's embedded excerpt. Long-press an eligible message
to reply with a quote. The app rechecks the original in the same conversation
before submission; it never substitutes a plain text send if the reference
is no longer valid. Incoming group messages need a verified member identity
before they can be quoted. The app saves messages, recall
markers, cursor and unhandled commands together in protected app storage. Pinning, unread state, and replies
are local; the app does not connect to WeChat. The text outbox saves its
operation ID and recipient before submission. A missing or mismatched receipt
is shown as requiring confirmation and is not replayed after a restart.
The bundled driver records a local demonstration, not a server receipt.

In Settings → Account Session, the bundled local driver lets you try approval,
cancellation, and foreground resume without opening a socket. The separate
Check Local Transport button opens a bounded connection to a temporary
loopback HTTP server on the device and does not contact the internet.

The Rust native adapter uses upstream QR, account-sync, and guarded text-send APIs. Its TCP driver
requires explicit host, port and address rules. The upstream HTTP layer does
not follow redirects, and the driver cannot silently connect outside the
rules. The adapter keeps accepted credentials in Rust and exposes no
credential-import path. The default iOS app starts in demo mode. On an iPhone,
choose Add WeChat Account to display a QR without typing an account ID.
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
HTTP sticker links use HTTPS on the same host and path; private DNS answers
and redirects are refused, and the original digest and length are still checked.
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
still requires an active scene. By default the app requests one code. For a specific
attempt, choose up to three replacements for unscanned codes that expire.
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
MCP login requests do not opt into automatic replacement.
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
account. Accounts without valid saved credentials still require QR approval. Shortcuts use that selection;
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
Synced call history appears separately as a call bubble with the readable
status or duration when supplied. It can be searched but cannot place a
call, quote the record or trigger keyword forwarding.

Search from the Messages tab to find synced contacts, rooms, message excerpts,
and incoming friend requests together. Search runs against a local committed
snapshot in the background; results are discarded if the account or latest
snapshot changes. Switch scope without changing the inbox
filters; when a message category is active, it applies only to message hits.
For people and rooms, separate terms with spaces to match across the saved
remark, nickname, alias, room name and account ID. Message excerpts still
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

Use the chat menu to copy a local conversation link, or long-press a synced
message to copy its message link. A photo or video can also have a media link.
Paste the link into a note and open it on the same iPhone. In XiaoeMei, connect
to the same account yourself and tap Open on the link banner. Message links
locate the original; media links offer a separate preview action. Opening
does not connect, send, mark the chat read, or automatically download media.
The URLs contain encrypted references, not plaintext IDs or message bodies.
They don't grant access, work on another device, or recover recalled messages.
If the other app does not open custom links, use Settings → Paste Local Link
(粘贴本机链接) and paste it yourself. This is the same confirmation flow,
not an automatic clipboard read.

A chat message containing just one HTTP or HTTPS address opens the same
destination review as a link card. Confirm the visible address before
handing it to iOS. The app does not load a preview automatically, and
mixed text remains non-tappable. Copy Original still copies the source text.

To inspect differences against a previously exported dev WCDB mirror, open a
conversation and choose Compare Mirror Copy (对比镜像副本) from the attachment
menu. Select a standalone SQLite snapshot of the account's `wcdb_sync.sqlite`
mirror in Files, not a live database or a `-wal` file. SQLite's `VACUUM INTO`
can make a standalone copy without changing the source. The app accepts up
to 64 MiB and 5,000 rows for the selected conversation. It matches exact
server IDs, compares plain text when possible, and shows recall differences.
For longer conversations, choose a smaller date range before selecting the
file. Tap a result to compare short plain-text excerpts side by side; both
excerpts stay hidden if either side has a recall. Switch to **时间线** to browse
dated groups of up to 40 results, with clearly labeled phone and mirror
excerpts. Only phone originals can be opened in chat. A session change or
backgrounding clears the temporary comparison. It checks only the snapshot's time window
when reporting phone-only rows. The comparison is temporary and never merges
records, downloads media, or needs a running desktop host. It is not a live
WCDB connection or a reader for the official iOS app's private database.

For several conversations, open Settings → Storage → **多会话镜像对比**.
Select up to 16 local conversations and a date range, then choose one mirror
snapshot. The 5,000-row limit is shared across the selection. Open a
conversation's result to see its differences without selecting the file again.
A conversation missing from the snapshot is shown as missing, not as evidence
that any messages were deleted. Results are cleared on session change or
backgrounding. No live desktop connection is needed to read the file.

In a connected conversation, **导出会话镜像** prepares a SQLite copy for
read-only comparison of the chosen dates. The default omits all message text. A separate
option includes comparable, non-recalled plain text. The copy contains
only this conversation's synced server IDs, timestamps and recall markers,
never credentials, drafts, attachments, quoted originals or retained recall
snapshots. Review the counts before saving to Files. A newly recalled
source invalidates an unsaved review. Each copy is limited to 5,000
messages and 16 MiB, and can be used in **对比镜像副本**. This is not
an official profile backup or an import that changes the inbox.

In Settings → Storage → **导出多会话镜像**, review up to 16 exact conversations
and their row counts, then save one SQLite file with the same privacy defaults.
The row and byte caps apply to the entire file. This output can be compared
in the multi-conversation view; neither action requires a running desktop.

Messages → Group Mentions lists mentions already projected into this phone's
inbox by the Rust bridge. Filter direct mentions or mentions of everyone, or
search group names, verified sender names and message excerpts. An item that
mentions both is shown once as a direct mention. Tapping an item locates its
exact original without marking the conversation read. Outgoing, recalled and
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
names can help find a verified sender; MCP searches do not use those
private names. Search labels never become the name sent in an @ mention.

Open Local Conversation Search from a conversation menu or its directory card
to page through already synced history, search text, or inspect an exact result
without changing unread state or downloading attachments. **按日期查找**
filters the visible local results by one day in the phone’s time zone, and can
be combined with a keyword. The reader and on-device assistant filter history
in the background. The date filter does not change the assistant’s read
scope. The native read capability cannot select another account or conversation. Its opaque cursors
and message IDs are scoped to the open view, and recalled rows are excluded.
On iOS 26 and later, if Apple Intelligence's on-device model is available, you
can explicitly ask it about the selected conversation. It can read bounded
previews through the same history, search and exact-message tool. It has no
write tools or cloud model fallback. Closing the view revokes access.
The reader and model can check which variants a synced media message offers,
including verified temporary copies and automatic transfer progress. They
never initiate a transfer or return a file path or attachment contents. Open
the exact original message to use the normal, user-controlled attachment actions.
Long-press a synced incoming text message and choose the on-device reply
action to draft a reply directly, or expand it in the conversation reader.
Only the selected
message preview and the person's optional direction are supplied for drafting.
Edit the suggestion and choose to fill the empty composer; it cannot replace
an existing draft or send a message. To include a quote, explicitly enable it
in the editor. The chat's Send button submits to that conversation without a
second tap. An invalid quote is never silently downgraded to plain text, and
a recalled original invalidates its suggestion. Mentions of everyone still
require confirmation.

Settings → Local Chat Archive grants one foreground session read access to
explicitly selected conversations. You can list threads, read history, search
across the selection, locate an exact message and check media status. The
archive view and on-device model filter message history in the background. Paging
keeps the result order while rechecking the current scope and recalls; newer
messages appear on a fresh search. Asking the optional on-device model about
the archive requires a separate confirmation for each question.
Tap View Attachment on an eligible result to open the normal iOS preview,
playback or verified download controls. This reuses the existing media cache
and protocol, and rechecks the original message and archive grant before
loading and using a copy. Browsing an archive does not download media. The
on-device model can still check only media status, never bytes, and archive
sticker previews cannot change the WeChat sticker library.

Open Chat Files and Media from a conversation menu or its contact card.
Browse and filter images, videos (including Channels), files, links, voice
notes and stickers saved in that conversation. Images use an already
verified thumbnail when present; browsing never starts a download. Tap an
eligible item for its regular preview and explicit save options, or locate
the exact original. Previous and Next move among the loaded previewable
items. The shelf does not mark the conversation read.

Settings → Local Tasks shows this phone's local send receipts and the current
connection's media downloads. Filter for sends that need attention, are waiting
to sync, or already appear in the conversation. A service receipt is not a
sync or read receipt. Once the exact sent message appears, the task opens that
message rather than its local placeholder. Download progress is not a verification receipt, and a completed
download does not imply a retained copy. Where the message is still accessible,
the task opens its exact position without marking it as read. Opening the task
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

Settings → Sync Activity shows the latest message sync, recall and confirmed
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

Settings → Storage → Local Recall Snapshots (**本机撤回快照**) is off by
default. When explicitly enabled, subsequent verified recalls can leave a
display-only snapshot of the body or attachment summary already present in
the same account's protected inbox. It does not backfill history, recover
attachments or keep embedded quote text. Normal timelines, search results,
exports, notifications and Local MCP still treat recalled content as
unavailable. The separate viewer works only while the phone is unlocked
and the selected account is connected in the foreground. Clear the log
without stopping retention or turn retention off and clear it atomically.
Retention is bounded to 256 recent entries and a local byte budget.

Settings → Shortcuts optionally allows the authorized account's last saved
counts to be read by Apple Shortcuts on this iPhone. In Shortcuts, add the
Read Local Count action and choose unread messages, sends to review, retained
sync events to review, or unseen events pruned locally. The action returns an
integer for use by later shortcut steps. It requires the phone to be unlocked,
does not reconnect, and cannot read identities, message bodies or attachments.
This permission is off by default. It can be turned off while disconnected;
terminal logout also revokes it. No HTTP or SSE listener is started.

In an authorized build, Settings → Automation → Keyword Forwarding can
send excerpts of newly committed live incoming messages to up to four
selected WeChat conversations. It is off by default. Choose sources,
case-insensitive keywords, or the all-new-messages mode, then confirm the
exact recipient IDs. The source conversation and a short excerpt are sent
as text, never attachments. History and outgoing messages are not forwarded;
the active receive session and current rule are rechecked before sending.
The existing outbox records each source and recipient before one attempt.
The app caps forwarding bursts and never retries an uncertain outcome.
Use Pause to stop future attempts; check Local Tasks for WeChat outcomes.
Choose **测试已保存的微信收件人** to test one exact saved recipient at a time,
even when the rule is paused. Confirm the ID and the fixed test text before
sending. The test includes no chat excerpt, has its own Local Tasks entry
and is not retried automatically. Server acceptance does not confirm delivery.
Open **关键词投递记录** to review recent WeChat and Webhook attempts together.
Filter by channel or outcome, or search by source, destination, or match.
The history uses existing receipts and shows short source excerpts only while
the original is still readable; it does not make a new copy of the message.

Choose **从 Chatlog 导入** and select a copy of `chatlog.json` in Files to
fill the rule editor for the exact signed-in account. No last-account fallback,
database keys, historical messages, or login data are imported. A Webhook
can be selected only if its exact address was already configured on the
iPhone. The import does not change the running rule. Review, save and, if
needed, separately enable the new rule.

The shared conversation picker in Keyword Forwarding, Scheduled Summaries,
and MCP Access searches the active account's local directory. Filter to
groups or non-groups without losing your selection. The Selected section
shows exact IDs and lets you remove a conversation even when it no longer
matches the current search. Picking or clearing a conversation does not
send anything or save a rule.

In the same panel, an authorized build can offer a Webhook instead of,
or in addition to, WeChat recipients. An integrator provisions up to four
exact URLs in the optional profile field `keywordWebhookUrls`. Each URL
must use HTTPS on the default port with an explicit path, no userinfo,
query string or fragment, and an independently approved public `:443`
hostname/address pin in `endpoints`. Do not embed secrets in bundle URLs.
For iPhone Direct Connection, disconnect and choose Settings → Webhook
Receiver to prepare one exact public HTTPS URL. Preparation resolves
only its hostname and sends no test or chat. Adding, re-pinning, or
removing the route prevents previous Webhook approvals from taking
effect; reconnect and separately review the forwarding rule. WeChat
recipients and prior delivery records are not changed.
The app only posts to the selected exact address after a local confirmation.
Rust verifies TLS for the hostname and does not use DNS fallback, proxies,
redirects or retries. The JSON event uses the upstream field names, but
limits `body` to 240 Unicode scalars and never includes attachments. The
optional test button sends synthetic JSON without account or chat data.
Webhook history shows whether the endpoint accepted the request; acceptance
is not evidence the receiver processed it. Neither route runs in the background.

For login before the inbox is connected, open **Authorized Connection → MCP Login
Management**. This is a separate endpoint and token from MCP Access. It exposes
only `wechat_login` for the single configured account (`accountId: "iphone"`),
not chats, contacts or session credentials. It uses the same loopback or trusted
Wi-Fi HTTPS setup described below. The grant ends after ten minutes, on leaving
the page, or when the app loses the foreground or the phone locks.

1. Use `status` to read the connection state. `start` proposes a new login;
   use `force: true` to prefer a new QR instead of restoring saved authorization.
   Approve the request on the iPhone, then use `wait` with its `operationId`.
   iOS returns immediately; clients should poll no faster than `pollAfterMs`.
2. Scan the QR shown on the iPhone. If you need to display it on a trusted MCP
   client instead, tap **Share this QR for 30 seconds** on the iPhone.
   `start` and `wait` can then return that QR until it is scanned or the share
   expires. Sharing does not approve the login.
3. `disconnect`, `logout` and `forget` each need iPhone confirmation.
   Disconnect retains saved authorization. Logout reports the native result
   (which can be unknown). Forget needs `confirm: true` in the client and only
   removes local saved authorization; it does not erase messages.

Settings → Automation → MCP Access gives an explicitly authorized
client up to ten minutes to read previews of selected local conversations.
Use the loopback option for on-device debugging. Clients on a trusted
Wi-Fi network can connect directly to the iPhone using the LAN HTTPS option.
Enter this iPhone's private Wi-Fi IPv4 address and import a password-protected
PKCS #12 server identity whose certificate covers that IP. Install the
appropriate public certificate trust in the client; do not bypass TLS
verification or forward the port outside the LAN. The app never saves the
PKCS #12 password or copies the identity file into its storage.

This is a stateless Streamable HTTP endpoint on `/mcp`, using protocol
version `2025-06-18`, JSON POST responses and no SSE. Use the exact URL
and the temporary Bearer token. Requests from browser Origins are refused.
Tools list the current local account alias and granted conversations, read
or search message previews, and inspect scoped mention, Webhook and summary
records. They do not return credentials or recalled text. Use
`wechat_message` for an exact saved message ID returned by this grant, and
`wechat_media` for the attachment's availability. Enable Allow Small Cached
Attachments at grant time to let an explicit `includeBytes: true` request
return one already verified copy, when supported. There is a 96 KiB limit
per copy and 3 MiB per grant. A requested variant never falls back to
another one. Returned originals can contain source metadata. Missing media
is not downloaded, private file paths are never returned, and an image
preview of an animation shows only its first frame.

To follow local sync changes, turn on **Allow replaying sync events** before
granting MCP Access. `wechat_events` lists message commits, updates, and
scoped recall and group changes for the selected conversations only. Archive
access alone does not grant events. Event records do not contain message
content. When a message is still readable, its `messageId` works with
`wechat_message` during the current grant.

Start from the retained history, or use `newest: true` to get a checkpoint
without older events. If there is no journal yet, retry without `after`.
After processing a page, save its `nextCursor` on the
client and pass it as `after`; keep paging while `hasMore` is true. The saved
cursor can resume on the same iPhone after the owner grants the same set of
conversations again. `cursor_expired` means earlier records were pruned;
`cursor_invalid` means the checkpoint no longer matches. In either case,
choose a new starting point. There is no SSE stream, background listener,
or server-side acknowledgement. Reading the feed does not mark messages read
or advance the phone's Sync Activity review position.

Enable **Allow Reading Task Status** to use `wechat_tasks` without operation
permissions. Call `list` with a selected `threadId` and `kind: "send"` or
`"download"`, then use `get` with the same thread and a returned `taskId`.
Download entries distinguish an encoded voice original from decoded audio.
An entry with `quote: true` refers to media in the message's quoted source.
Send receipts distinguish WeChat acceptance from synchronization into the
conversation. Downloads show current or recent local progress; those records
do not survive reconnecting the phone's session. Task IDs apply only to the
current MCP grant. A returned `messageId` works with `wechat_message` when the
message is still readable. Task status does not share file bytes, start a
transfer, mark a message read, cancel a send, or retry an uncertain task.

With task status and operation requests enabled, separately opt in to proposing
cancellation of queued text. Call `wechat_cancel_queued_text` with the selected
`threadId`, a queued text `taskId` from that grant and a stable
`idempotencyKey`. Nothing changes until the iPhone owner confirms the exact
text and recipient. Use `xiaomei_request_status` with the returned `requestId`
to check for `queued_text_cancelled`. That status means the local queue was
updated, not that a notification was sent to WeChat. Submission already in
progress, accepted sends, uncertain sends and downloads cannot be cancelled
this way.

Use wechat_history or wechat_search with a threadId from wechat_threads
to read or search one selected conversation. For a separate account-wide
read scope, turn on Allow Local Account Archive. The confirmation shows
how many locally retained conversations are included; new conversations
are not added to that grant. Use wechat_archive_threads, wechat_archive_history,
wechat_archive_search, wechat_archive_message and wechat_archive_media
with archive IDs and cursors. Archive search may span that grant or one
archive thread. Neither set of tools marks a chat read or backfills history.
An archive ID cannot be used to send, call or recall in the normal tools.
Showing full link destinations, sharing small cached attachments, or
proposing reviewed downloads in the archive each needs a separate
archive switch, even if the corresponding selected-chat switch is on.
Quote results distinguish an excerpt carried in the reply from an
original retained on this iPhone. wechat_media with quote: true reads
that state without a download. If the same-conversation original is
available, originalMessageId is a grant-scoped ID for separate media
lookup. A supported image or ordinary sticker embedded in the reply
can also be opened from its chat bubble without the original. For MCP,
use an advertised embeddedVariants value with quote: true and download:
true on the parent message. The same iPhone approval and size limits
apply. Quoted web cards use the iPhone's address review before opening
in the browser; the app does not fetch their thumbnail or preview.
With Allow Reading Link Card Addresses, exact message and quote lookup
also return the card metadata and full destination (including its query
string). This is off by default and does not extend the selected chats.
History pages still omit structured addresses. When a recall is synced,
the app removes the excerpt and blocks the quoted address, new downloads
and further chunks for that source.
Enable Allow Proposing Attachment Downloads to request an exact version
from one selected conversation. Call wechat_media with messageId,
variant (or quality), download: true and a stable idempotencyKey. The owner confirms
each request on the iPhone. Poll xiaomei_request_status; when it returns
transferId, call wechat_media with that ID and the original messageId.
Follow nextOffset and check the whole copy's byteCount and sha256 before
using it. The grant allows two copies up to 8 MiB each, in chunks of
at most 256 KiB. Specify either variant or quality (best, original,
standard, thumbnail, normal or encoded). Explicit quality does not
fall back to another representation. For a supported Channels card,
thumbnail selects the cover rather than the video. For voice, normal
is decoded WAV and encoded is the verified SILK stream. Plain image
previews are JPEG stills and files/videos use the selected variant.
Some sources have no size until downloaded; oversized results are not
shared. No paths or source packets leave the phone. A recall, changed
source, or closed grant blocks further chunks; it cannot retract bytes
already received. Downloads do not mark messages read.
Enable Allow Local Group Members when reviewing the grant to expose
`wechat_group_info` for selected ordinary groups only. It pages cached names
and roles and uses the grant's opaque group and member IDs. It does not
refresh a roster, send messages, or return your private contact remarks.
Missing names or members are not proof of absence.

To propose group changes, also enable **Allow Proposing Group Management**
and operation requests. Call `wechat_manage_group` with a selected
`groupId`, an `idempotencyKey`, and one `action`:

| Action | Additional input |
| --- | --- |
| `rename` or `my_name` | `name`; use an empty name only to clear your group nickname. |
| `remove_members` | `memberIds` from `wechat_group_info` for the same group. |
| `add_members` | `contactIds` from `wechat_contacts`; requires the contacts grant. |
| `clear_announcement` or `leave` | None. Leaving keeps the saved transcript on the iPhone. |

On iPhone, first read the latest WeChat group information, then confirm
the specific change. Role, membership, and current group data are
checked again before submission. Poll `xiaomei_request_status` for the
result. Uncertain operations are not replayed; use the iPhone's group
management screen to check the result of an uncertain departure.

Separately enable Allow Local Friend Requests to expose `wechat_contact_request`
for synced incoming and outgoing records, including accounts outside the
selected conversations. It returns account names and greetings, never
verification packets. With operation requests enabled, an actionable
incoming record can be submitted for review. The iPhone owner must approve
it separately; acceptance does not extend the MCP grant.

Separately enable Allow Local WeChat Contacts for `wechat_contacts` list,
find, get and lookup. This covers the active account's cached ordinary
contacts, not just the selected chats. It shares usernames, nicknames and
aliases without private remarks or the iPhone address book. Results may
be incomplete; reads never refresh the directory. Use grant-scoped IDs
from list/find for exact get or lookup (up to two IDs).
With operation requests also enabled, remove stages one contact by that
opaque ID and a caller-supplied idempotency key. The owner first approves
a live check, then explicitly confirms deletion of that exact contact.
Local chat history is kept. Poll status by requestId or the original
idempotency key; an uncertain or previously recorded attempt is never
replayed automatically.

To propose a new group, enable **Allow Proposing Group Creation** as well
as contact access and operation requests. Call `wechat_create_group` with
2 to 40 distinct `contactIds` from `wechat_contacts`, an optional `name`,
and an `idempotencyKey`. Review the exact name and list on iPhone before
confirming. The new group is not added to the grant. Poll
`xiaomei_request_status`, or submit the same draft and key after a new
grant to retrieve its recorded outcome. For an uncertain result, check
the group on the iPhone rather than trying the same list with a new title
or key.

With **Allow Proposing Remark and Privacy Changes** enabled,
`wechat_contact_settings` accepts one `contactId` from the active contacts
grant and an `idempotencyKey`. Use `action: "remark"` with the new `remark`
(an empty string clears it), or `action: "privacy"` with a Boolean `value`
and one `field`: `chats_only`, `hide_my_posts`, or `hide_their_posts`.
The iPhone owner first reads the current setting from WeChat, then
confirms the exact change. Chats Only preserves existing Moments limits.
Poll `xiaomei_request_status` for the result without revealing the old
remark or privacy values. An uncertain or partially confirmed change
is not automatically retried.

With Allow Proposing Friend Discovery and Addition enabled, the client can
request `wechat_contacts` search for one exact WeChat ID, then poll its status
for a short-lived `recipientRef`. The iPhone owner approves the lookup first.
To request a send, use `wechat_contact_request` send with that reference,
an optional greeting, and an idempotency key. The owner separately reviews
the exact matched account and greeting before submission. The reference
does not expose a verification ticket and is scoped to this grant. Check
send status with the same key rather than repeating an uncertain request.
By default the grant is read-only. A separate switch exposes
`wechat_send_text`, `wechat_send_share`, `wechat_recall`, and `wechat_scheduled_summary_run` as **requests**,
not direct actions. Each request is reviewed in the app; `sendNow`
requires a second approval that displays the generated text and the
configured recipients, all of whom must be in the grant. Poll
`xiaomei_request_status` with the returned `requestId`. For text, keep
the same `idempotencyKey` when polling or retrying the request; the
local outbox does not submit that key a second time. A successful MCP
request does not mean the message was sent or received.

To quote a supported saved text, pass its opaque `messageId` as `replyTo`
with the same conversation's `threadId`. To add a real group mention, grant
group-member access and set `mentionMemberIds` to member IDs returned by
`wechat_group_info` for that group. Owners and admins can instead request
`mentionEveryone: true` where the group supports it. The app shows the
quoted text and mention recipients before approval. If the source is
recalled, members change, or permissions are lost before sending, the
request is not submitted. Do not reuse the same idempotency key for
different text, quotes, or mention recipients.

A link card request shows the exact conversation, full URL, title,
description and any thumbnail URL before approval. Review does not open or
fetch those URLs. Reusing the same link key and card returns the existing
receipt even after the grant ends, so it does not send again. A changed
recipient or changed card requires a different request.

To send a client-supplied original file, enable **Allow Proposing File
Sends**. Call `wechat_send_file` with `action: "begin"`, a selected
`threadId`, the `name`, `byteCount`, lowercase hex `sha256`, and a stable
`idempotencyKey`. Use the returned `uploadId` to `append` base64 `data` at
the returned `nextOffset` (up to 10 KiB raw per call). Use `status` to
resume a partial upload within the grant, or `discard` to remove it
before proposing the send. One file of up to 4 MiB may be staged at a
time, with an 8 MiB upload budget per grant.

Call `send` with the upload ID to verify the full byte count and SHA‑256
and ask for approval. The iPhone shows the destination, filename, size,
and digest without opening the file. After approval, the app sends it
as a regular file, not as a photo, video, or voice note. Poll
`xiaomei_request_status`; if the grant has changed, repeat `begin` with
the same file details and key to look up the receipt without uploading
again. Uncertain sends are never retried. Closing the grant discards
unsent files. Use the iPhone's attachment picker for larger files.

Enable **Allow Proposing Image Sends** separately to use
`wechat_send_image` with the same staging actions and limits. Set
`quality: "standard"` (the default) for a compressed JPEG, or
`quality: "original"` for the native original-picture route. Original
JPEG bytes are preserved; other supported formats are converted to
full-size JPEG. Animations send the first frame. The iPhone shows a
preview and discloses conversions or possible source metadata before
the owner approves. The image and file tools share one upload slot;
an upload ID and its approved quality cannot be changed at send time.

Enable **Allow Proposing Video Sends** separately to use
`wechat_send_video` with those same staging actions and limits.
`quality: "normal"` (the default) sends the app's compatible MP4;
`quality: "original"` preserves the uploaded video bytes and creates
a separate compatible playback copy. The tool accepts supported local
MP4/MOV-family containers with one video track, up to 120 seconds.
Preview the compatible copy and confirm the destination and quality
on the iPhone before sending. Video, image, and file sends share one
upload slot, and switching tool or quality cannot reuse an active
upload or a previous send receipt.

Enable **Allow Proposing Voice Message Sends** to use `wechat_send_voice`
with the same staging actions and upload limits. The app imports audio
supported by its local decoder, including supported SILK, without using
the microphone. On iPhone, review the duration and segment count, listen
if needed, and confirm the selected conversation. Up to five minutes of
decoded audio are sent as one to five native voice messages, at most 60
seconds each. Longer recordings are not silently trimmed.

Check `confirmedParts` and `totalParts` in the request status or repeat
`begin` with the same metadata and key after reconnecting. If any segment
is uncertain or rejected, later segments stop. The original request will
not resend any segment. Use individual scoped message IDs for recalls,
not the voice batch's request ID.

`wechat_recall` takes exactly one of an opaque message ID from this grant
or an accepted text, link, sticker, image, video, or file request ID from the same grant. The iPhone
checks its own send receipt and shows the exact conversation and message
before approval. An already recalled message returns its status without
sending a second command. An uncertain attempt is never replayed.

Enable Allow Proposing Voice Calls to use the wechat_call tool for a
selected conversation. It reads local call status and can propose a
direct dial, answer or decline of a current direct voice call, group start,
join of an existing invitation, additional
invites to a group call started here, or a local hangup. Each operation
needs a separate confirmation on the iPhone. Group start and invite
also need the group-members grant and member IDs from wechat_group_info
for the same group. Hangup does not disband the group call. Microphone
and call audio stay on the phone; they are not returned to MCP.
For `answer` or `decline`, pass the `incomingId` from the selected
conversation's current `status`. The ID expires with that call and
cannot be used for a different conversation or a new invitation.
Answer requires microphone permission; decline does not. Video calls
can still be handled in the native app, not through these two actions.
Poll the request for `call_declined`, `call_invitation_ended`, or an
uncertain outcome. `phone_approved` for answer does not mean connected.
Use a stable idempotencyKey with each proposal. A consumed key cannot
dispatch again, including after reconnecting. The request status
phone_approved is not a network or call result; poll wechat_call status
by threadId to see current local activity.

Enable Allow WeChat Saved Stickers for the wechat_stickers tool. It
shares the account's Saved list, not official packs. The phone loads
the list when the grant starts; refresh it in the app. List/get return
positions and IDs for this grant. Turn on operation requests to propose
adding a received sticker from a granted message, moving it, or removing
it from Saved. Move and remove require the listed revision; the phone
checks the current order again before submitting. The user can preview
the selected sticker on the phone before confirming. These commands
do not send messages or remove a sticker from chat history. Poll the
request ID or the original idempotency key; an uncertain change is not
replayed.

To send a Saved sticker, enable both Saved Stickers and operation requests.
Call `wechat_send_sticker` with a `threadId` from `wechat_threads`, a
`stickerId` from the current Saved list, and an `idempotencyKey`. On the
iPhone, preview the exact GIF and confirm the displayed recipient. The
app checks that the sticker is still saved before handing off the send.
This does not share the GIF with the client. Use the same key for the same
sticker and conversation when checking an uncertain result; it will not
send again. Official packs and prepared but unsaved stickers are not
available through this tool.

For media sharing, also enable Allow Proposing Sticker Creation and Sharing.
Use prepare with an idempotency key; the owner picks an image, GIF or
video in iPhone Photos or Files, sets the size and clip options
in the existing maker, then confirms sharing the generated GIF only.
Poll the request ID for preparationId. Preview and download accept
one preparationId or stickerId; Saved media requests ask the owner to
first load a local preview, then approve sharing that exact sticker.
Preview returns a PNG of representative frames. Download returns chunks
of the unchanged original: append the blob contents in nextOffset order,
then check byteCount and sha256. Each chunk is at most 96 KiB. No path on
the iPhone is exposed; choose a destination in the client. Prepared GIFs
can also be added to Saved by preparationId, with separate phone approval.
Shared bytes and handles expire when the grant closes.

To request read sync, turn on **Allow Proposing Read Sync** under operation
requests. Call `wechat_mark_read` with `action: "status"` and a selected
`threadId`, then use `action: "request"` with the returned `boundaryId`.
On iPhone, verify the conversation and cutoff time. The approval marks that
conversation locally read through the shown position and sends one notification
to WeChat. If a newer message changes the position before approval, request a
new boundary. Poll `xiaomei_request_status` or inspect the latest receipt with
`status`; an uncertain notification is not resent. Archive access alone does
not allow read changes. Reading history and replaying events still do not mark
messages read, and the client cannot automatically mark chats read after handling.

To change pinning or mute settings, enable **Allow Proposing Pin and Mute
Changes**. `wechat_thread_preferences` with `action: "status"` shows the
cached values for a selected `threadId` without contacting WeChat. To propose
a change, use `action: "request"`, `kind: "pin"` or `"mute"`, a Boolean
`value`, and an `idempotencyKey`. On iPhone, first check the latest settings
from WeChat, then confirm the exact change. The review shows if it will also
unfold a group. If WeChat already has the requested setting, no change is
sent. An uncertain change is checked by a fresh read, not by replaying it.

MCP cannot start a message sync or independently start media downloads. Closing the settings
screen, leaving the foreground, changing the account session or locking the
device ends the grant. Public Internet hosting and Mac WCDB tools are not
provided by this iPhone endpoint.

Settings → Automation → Scheduled Chat Summaries saves per-account rules for
selected conversations. Choose a daily, weekly or hourly schedule and a
message window, or tap the rule's play button to generate a preview now. The schedule is
checked only while the authorized app is in the foreground; after returning,
one overdue run can catch up instead of replaying every missed interval.
Rules default to the Apple Intelligence on-device model on iOS 26 or later.
On an authorized build, Summary Model settings can optionally use an
OpenAI-compatible completion service. Provision up to four exact URLs
ending in `/chat/completions` in the optional `summaryModelUrls` profile
array, with an explicit public HTTPS pin per host in `endpoints`. URLs
cannot share the account route or the exact keyword webhook destination.
Select the endpoint and enter the model name and API key in the app. The
key is stored in the device-only Keychain and requires a device passcode.
For iPhone Direct Connection, disconnect and use Settings → DeepSeek Access
to explicitly resolve and pin the provider's fixed
`https://api.deepseek.com/chat/completions` endpoint. This does not send
an API request or change the WeChat route or saved login. Reconnect by
choice and enter the API key under Summary Model. Pausing the route blocks
external requests but retains the saved key and earlier rule authorizations;
use Stop External Model to remove the key and revoke those authorizations.
With the exact DeepSeek endpoint configured, Summary Model can fill the
model and API key from a Chatlog DeepSeek JSON file selected in Files. It
ignores file-supplied endpoints. Review the draft and save it explicitly
to use the device-only Keychain; import never tests the route or enables a rule.
Test Connection sends synthetic text only, never a chat excerpt. Each
external rule requires separate confirmation of its sources and endpoint;
changing model settings revokes these confirmations without falling back
or sending to a replacement endpoint. Authorized requests contain the
rule name, focus and bounded excerpts, but never attachment bytes.

A job shows how many local messages were included and which kind of model
generated it. If an input is recalled or its conversation becomes inaccessible,
the result is hidden. Prepare a draft to review the wording and select a
recipient yourself. Automatic delivery is off by default. To enable it,
confirm the exact source conversations and up to four WeChat recipients.
Only a fresh scheduled result is eligible for automatic delivery. Manual
previews and past jobs never dispatch without a new explicit confirmation.
In History, search by rule, summary text, or recipient; filter by rule
and latest delivery status. To send an existing summary, choose up to four
current conversations and review the exact outgoing text and recipient IDs.
History shows per-recipient submission status for each of the latest eight
manual batches, separate from scheduled delivery. An uncertain outcome is
not retried automatically. In History, use **删除筛选结果** to remove only the
records matching the current keyword, rule and delivery status, or swipe a
row for single-record deletion. Clear all history with no filters. The
confirmation shows the number of records and stops if that reviewed set
changes. Clearing history leaves rules, chat messages and outbox receipts intact.

Ordinary chat composer drafts retain text, the original quote ID, and
group mentions for the same account and conversation on this iPhone.
On narrow layouts or at accessibility text sizes, the composer gives the
text field its own full-width row. The photo, mention, and voice or send
controls remain below it. A saved draft is marked in the chat list.
Reopening a draft does not send
anything. A recalled quote or a changed mention permission still blocks its
send until you revise it. Adding a confirmed message to the outbox removes
the editor draft in the same protected write; a disk failure keeps the
draft and doesn't enqueue the send. Local model suggestions, Shortcuts
drafts, and selected attachments still have their own temporary lifetimes.

The Prepare Text Draft action takes text and an optional exact conversation
ID. It opens the app with a draft banner but does not connect or send. Review
the text and recipient in the app, or select a known recipient if no ID was
provided. An explicitly supplied ID is never replaced with a similar match.
The draft is held only in memory for up to three minutes and is discarded
when the app goes to the background. It does not replace any conversation
composer. Only the app's final confirmation writes the ordinary outbox
entry and requests the existing Rust text-send path.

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
While connected in the foreground, the app tries one exact roster read per
announced version. Only a complete roster at that version or newer restores
membership controls. If the read fails, the group details can refresh it manually.
A newer group-detail version separately hides the cached announcement until
a scoped, read-only refresh verifies current membership and the announcement
version. The group management screen can show the current announcement and its
publication time when provided. Clearing an announcement still requires fresh
management authorization, not a cached read.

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
There is no automatic QR fallback or background connection.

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
from the last committed inbox cursor, not a separate copy of the history.
Rust wakes Swift when the connection state or pending hints change. The
bridge coalesces repeated hints and revokes the wake subscription when the
foreground session ends. Swift no longer reads status on a one-second loop;
committing a sync updates the heartbeat cursor separately from hint delivery.
Manual and scheduled message reads use that socket when ready and fall back to the
authenticated short link otherwise. Authorization settings show the last
sync outcome code and transport, without including account or chat data.
User operations have priority,
and repeated hints merge into one pending read. When the notification link
drops, the app retries it with 5–60-second backoff. While it is unavailable,
a guarded short-link heartbeat checks the committed cursor and requests
message sync only when the reply signals pending messages. Successful backup
heartbeats follow the server's 5–30-second bounded interval; failures back off.
A healthy long link uses its own notifications and heartbeat, not a periodic
empty message fetch or a duplicate short-link heartbeat. Initial sync,
foreground catch-up, explicit refresh and committed continuation still run
without waiting for a new hint. A rejected notification link can keep using
the guarded short-link path.
On restore, the iPhone checks the saved session with one heartbeat. If WeChat
explicitly rejects the session, the phone tries its saved renewal credential.
If renewal is also rejected, the phone keeps its device authorization and
offers confirmation on another signed-in device. It asks for a new QR only
when device authorization is missing, unreadable, or explicitly rejected.
Network errors, cancellation and expired confirmation requests do not clear
authorization. Authenticated reads that report a session rejection use the same recovery path as message sync.
The app never retries a possibly submitted write. After WeChat approves a QR
or a device confirmation, the app checks the account and opens it without a
second iPhone confirmation.
For an unlocked phone-direct account with an already-live socket, a normal
background transition does not close that socket. While iOS still executes
the app, it may receive hinted pages on that socket and post a generic local
notification and unread badge if enabled. There is no background heartbeat,
short-link fallback, reconnect or execution extension. Picture in Picture
still keeps its separate call-only permission. Returning starts foreground
reception and catches up from the last committed cursor. Locking the device,
terminating the app, or an explicit sign-out
does not preserve this in-memory session; valid saved authorization can
restore it later, except after sign-out. If an account change or send is already
in progress, the app disconnects rather than risk replaying the action.

When more than eight pages are waiting, the iPhone saves each validated burst
with its cursor and continues from that checkpoint while connected in the
foreground. A failed burst leaves earlier saved progress intact. The
conversation list offers Continue Sync. Catch-up history does not trigger
message banners, forwarding, or automatic downloads.

When the pending-command replay window fills, additional authenticated
commands are kept in a compact overflow archive in the same protected
checkpoint as the messages and cursor. The original records are preserved;
manual projection repair processes message commands in bounded batches.
The archive has its own 8 MiB limit within the checkpoint's overall limit.

Each connected account can keep up to 24,000 inbox records, including local
receipts, subject to an independent 32 MiB decoded checkpoint limit and an
8 MiB attachment-evidence limit. The app reads existing JSON unchanged and
can compress large new checkpoints. If a sync would exceed a limit, it
pauses automatic sync without dropping existing messages or advancing the
cursor. Older builds cannot read the new compressed checkpoints.

Settings → Foreground Message Alerts is an opt-in, per-account iPhone banner.
It shows newly committed unread incoming messages only after live long-link
activity. Pull-to-refresh, initial sync, catch-up, muted conversations and the
conversation currently being read do not produce banners. An unmuted state
must have been confirmed recently by normal conversation settings or contact
sync; alerts do not request extra metadata. The banner omits message text,
opens the exact original without changing unread state, and is cleared when
the app leaves the foreground. Tap **快速回复** in this banner to open a
composer for the exact conversation. Type and tap Send in the same view,
where the recipient stays visible. This sends only plain text, never a quote,
and does not mark the original read. The two-minute review expires on leaving the
foreground or if the original or connection is no longer eligible. A
submission with an uncertain outcome is not repeated automatically.
A separate **消息提示音** switch is off by
default and plays the same short bundled chime as the desktop app. It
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
upstream ContactSync stream with an independent cursor. It saves the cursor
together with a queue of exact contact lookups and keeps unknown commands
separate from the chat inbox. Sparse notifications cannot grant membership:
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
which copies are offered, verified locally or unavailable. For MCP, use
`wechat_media_lookup` or `wechat_archive_media_lookup` with `messageIds`
from the matching, explicitly authorized grant. Results preserve order;
an unavailable ID is reported per item. Batch lookup never shares bytes,
creates download tasks, or changes unread state.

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
The request is tied to the original message and account, and a recall removes its
local image descriptor. Previews are resized and stripped of metadata, not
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
Off is the default. Choose Wi-Fi or any available network and a 1–10 MiB
per-item limit. The app never scans the whole inbox for downloads. In a chat,
leave an older message on screen briefly to fetch its eligible image preview,
standard video, voice note or verified sticker. Pending work is withdrawn if
the row scrolls away before it starts. This does not fetch original photos,
original videos or files from history. New incoming messages may also fetch
eligible files and original media with a known size. An unannounced thumbnail
or CDN voice reserves at most 512 KiB; original photos without a size remain
manual.
The system path monitor gates automatic work and cancels it
when detecting a disallowed path. Low Data Mode prevents new automatic
transfers. The app downloads one item at a time through the same Rust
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

Settings → 本机性能 shows this app's CPU usage, resident memory, physical
footprint, and elapsed time from app initialization to the first interface.
It samples live CPU and memory only while the screen is visible in the
foreground. A separate row shows the latest app-wide logical write report
and its time window when iOS delivers one. This is neither real-time disk
I/O nor physical SSD writes; no report appears as unavailable, not zero.
The app does not save or upload the measurements. It links to the connected
account's storage details and does not monitor WeChat, other apps, or
desktop services.

Settings and the affected message show scoped automatic download activity.
Files, original photos and video show bytes staged when the length is known;
receiving the full length is labeled as verifying, not as a completed copy.
Recent failures and items skipped at the connection limit are distinguished.
A successful manual read clears the matching warning. Activity is temporary
and is removed when its source is recalled or the connection ends.

In a connected account, open a received voice message and choose **本机转文字**.
Select Mandarin, Cantonese, or English and start explicitly. The phone reuses
the verified Rust-decoded audio, retrieving the original from WeChat first if
needed. The system must support on-device recognition for the chosen language;
the app does not fall back to remote recognition. The results stay in the open
panel, not in chat history, and are cleared when the panel closes, the app goes
into the background, or the source becomes unavailable.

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
8,192 pixels per edge, and 64 million pixels). It can retain capture time and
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
over an explicitly approved HTTPS endpoint. Downloads are written to a
private temporary file, with progress and cancellation. Checked MP4/MOV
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
clear an existing announcement; the dev protocol does not support publishing
a new one. Leaving the group requires a separate confirmation. The app uses
the upstream leave sequence and preserves the chats already on this iPhone.
Sending to that group is disabled while the departure is unresolved and after
it is confirmed. Check Result reads state without repeating any leave command.

Open Chat Settings in a connected direct conversation or in a group's
details to read and change WeChat's mute and pin settings. These are
separate from local demo pinning. The app verifies changes against a
new contact read; confirmed settings also appear on the account's
conversation list. If enabling pinning or disabling mute will unfold a
group, the confirmation explains that effect. An uncertain change can
be checked without writing again.

Opening a chat marks it read on this iPhone only. In a connected direct
or group conversation, the conversation menu offers Sync Read to WeChat.
Confirm the chat and last message boundary: the app records the local
change first, then sends one read notification. It does not retry an
uncertain notification. Read controls received from the same account
clear only covered local messages, leaving newer unread messages alone.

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
protected iPhone storage for up to 14 days. Recall blocks access and removes
the cached copy; Settings can clear the cache. Mac-only sources cannot be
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
account, tap a supported single-video card, then Download Video. The
existing Rust protocol resolves fresh playback material from the account;
addresses in the message itself are never opened. The authorized profile
must bind `finder.video.qq.com:443` to an approved public address.
Playback and Save Video to Files use the same checked MP4. Saving copies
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
temporary copy; files already exported are kept. The app still requires a
verified, playable MP4 and limits each download to 32 MiB. Other Channels
formats remain metadata-only.

In a connected conversation, long-press a message sent by this installation
and choose Recall. The command uses the confirmed recipient and preserved
send receipt. Read the result next to the message. An uncertain result can
be reconciled by syncing the conversation; it is never sent again
automatically. Messages sent from elsewhere may not have the local
identity the recall command requires.

Choose Sticker from a conversation's paperclip menu to preview and send a
built-in design or a GIF selected from Files. GIFs up to 512 KiB are sent
with the existing sticker probe and continuation protocol, not as photos.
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
In a matching downloaded free pack, choose Export as GIF and select a
destination in Files. The ZIP contains numbered GIFs and an `index.json`
with original ordering, checksums and per-item outcomes. Valid original
GIFs are byte-for-byte unchanged, and supported stills use the shared Rust
converter. Export does not contact WeChat or change pack membership.

In Settings → Appearance, choose System, Light or Dark. The preview uses
the same colors as a chat and contains only sample text. The choice applies
to this app on this device, across accounts, and follows iOS when set to
System. The chat palette also provides variants for Increased Contrast.

The main tabs, iPhone direct setup, QR authorization, message and contact
lists, local chat search, and common text-chat actions use English on
English-language iOS and Simplified Chinese by default. Message content,
names and account IDs are not translated. The media shelf, photo and video
previews, file downloads, voice recording and playback, on-device voice
transcription, attachment review, group and friend management, and chat
settings also include English labels. Sticker creation, sticker-pack
management and export, link previews, and merged forwards are localized as
well. Incoming and outgoing calls, in-app video controls, group invitations,
and call results are localized. The iPhone Shortcuts actions
and settings, keyword forwarding setup and delivery history, and external
recipient consent include English text. Scheduled summary rules, external
model consent, history, and the send preview also include English labels.
The local task list, send receipts, sync journal and recall snapshots are
localized. Some advanced retry and integration panels still use Chinese.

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

For a private authorized device build, keep the integrator-supplied profile
outside the checkout. Pass its absolute path as the Xcode build setting
`XM_AUTHORIZED_PROFILE`; for example, append
`XM_AUTHORIZED_PROFILE="/absolute/private/path/profile.json"` to the build
command. The build checks the exact bytes using the same Rust configuration
parser as iOS before copying the resource into the app for signing. It does
not connect or sign in. Missing or invalid input to a requested authorized
build fails the build. Omit the setting for a demo-by-default build with
on-device preparation; rebuilding in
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
app or registering its local-chat link scheme. It always uses Rust sample
packets and an in-memory inbox, and rejects bundled authorized profiles.
Run and Archive still build the ordinary app. `build-for-testing` compiles
this configuration but does not install or run the test.

The macOS host checks exercise the Swift store against the real Rust bridge
without starting the iOS app or contacting the network:

```sh
cargo +1.93.1 build --locked --manifest-path ProtocolBridge/Cargo.toml
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/InboxChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/InboxChecks
ProtocolBridge/target/InboxChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/OutboxChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/OutboxChecks
ProtocolBridge/target/OutboxChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift App/NativeWorkspace.swift Tests/LiveBridgeChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/LiveBridgeChecks
ProtocolBridge/target/LiveBridgeChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/MessageProjectionChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/MessageProjectionChecks
ProtocolBridge/target/MessageProjectionChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/QuotedReplyChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/QuotedReplyChecks
ProtocolBridge/target/QuotedReplyChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/DirectoryChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/DirectoryChecks
ProtocolBridge/target/DirectoryChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/GroupMentionChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/GroupMentionChecks
ProtocolBridge/target/GroupMentionChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/PictureChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/PictureChecks
ProtocolBridge/target/PictureChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/AttachmentChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/AttachmentChecks
ProtocolBridge/target/AttachmentChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/VideoChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/VideoChecks
ProtocolBridge/target/VideoChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/VoiceChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/VoiceChecks
ProtocolBridge/target/VoiceChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerChecks
ProtocolBridge/target/StickerChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerLibraryChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerLibraryChecks
ProtocolBridge/target/StickerLibraryChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerPackCacheChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerPackCacheChecks
ProtocolBridge/target/StickerPackCacheChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/StickerMaker.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/StickerMakerChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/StickerMakerChecks
ProtocolBridge/target/StickerMakerChecks ../native-client-rust/crates/wechat-simulator/fixtures/sample.mp4
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ForwardedChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ForwardedChecks
ProtocolBridge/target/ForwardedChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/FriendChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/FriendChecks
ProtocolBridge/target/FriendChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/IncomingFriendChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/IncomingFriendChecks
ProtocolBridge/target/IncomingFriendChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactRemarkChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactRemarkChecks
ProtocolBridge/target/ContactRemarkChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactPrivacyChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactPrivacyChecks
ProtocolBridge/target/ContactPrivacyChecks
xcrun swiftc -swift-version 5 -import-objc-header App/ProtocolBridge.h \
  App/DemoStore.swift App/TaskActivity.swift App/SyncActivity.swift App/DirectoryModel.swift App/PictureModel.swift App/AttachmentModel.swift App/VideoModel.swift App/VoiceModel.swift App/StickerModel.swift App/StickerLibrary.swift App/StickerPackCache.swift App/ForwardedModel.swift App/TextOutbox.swift App/FriendRequests.swift Tests/ContactRemovalChecks.swift \
  ProtocolBridge/target/debug/libxiaomei_protocol_bridge.a \
  -o ProtocolBridge/target/ContactRemovalChecks
ProtocolBridge/target/ContactRemovalChecks
xcrun swiftc -swift-version 5 App/AccountConnection.swift Tests/AccountChecks.swift \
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
