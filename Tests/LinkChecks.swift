import Foundation

private final class LinkDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class LinkRecorder: LinkSubmissionDriver {
    let account = "fixture_self"
    let disk: LinkDisk
    let store: DemoStore
    var calls = 0
    var outcome: TextSubmissionOutcome = .accepted("18446744073709551613")

    init(disk: LinkDisk, store: DemoStore) { self.disk = disk; self.store = store }
    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome {
        calls += 1
        precondition(store.ownsPendingLink(intent))
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(snapshot.messages.contains { $0.delivery == intent.delivery && $0.attachedLink == intent.card })
        return outcome
    }
}

@MainActor
@main
private enum LinkChecks {
    static func main() async throws {
        let draft = LinkCard.draft(title: " 春天 & 出行 ", address: "HTTPS://Example.invalid?x=1&y=2",
                                  summary: " 仅文字，不加载网页 ", thumb: "https://example.invalid/image.png")!
        precondition(draft.canSend && draft.destination?.absoluteString == "https://example.invalid/?x=1&y=2")
        precondition(draft.destinationLabel == "example.invalid")
        precondition(LinkCard.draft(title: "emoji 👩‍💻", address: "https://例子.测试", summary: "", thumb: "") != nil)
        for bad in ["javascript:alert(1)", "file:///etc/hosts", "https://trusted.invalid@elsewhere.invalid/",
                    "https://@elsewhere.invalid/", "https:///ambiguous.invalid", "https://a.invalid\\b.invalid",
                    "https://a.invalid:0/", "https://a.invalid:65536/", "https://a.invalid/d e"] {
            precondition(LinkCard.webAddress(bad) == nil, bad)
        }
        precondition(LinkCard.draft(title: "\u{202e}spoof", address: "https://example.invalid", summary: "", thumb: "") == nil)
        precondition(LinkCard.draft(title: "a", address: "https://example.invalid", summary: "",
                                   thumb: "https://example.invalid:123/thumb") == nil)
        precondition(LinkCard.draft(title: "a", address: "https://example.invalid", summary: "",
                                   thumb: "http://127.0.0.1/internal.png") == nil)

        let disk = LinkDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = LinkRecorder(disk: disk, store: store)
        let incoming = ChatMessage(id: "6", threadID: "peer", body: "test", outgoing: false, timestamp: 1)
        let plain = ChatMessage(id: "7", threadID: "peer", body: "  HTTPS://Example.invalid/art?a=1  ", outgoing: false, timestamp: 2)
        let embedded = ChatMessage(id: "8", threadID: "peer", body: "See https://example.invalid/art", outgoing: false, timestamp: 3)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming, plain, embedded], deferred: [])
        }
        let reviewed = store.webLink(for: plain.key)
        precondition(reviewed?.host == "example.invalid" && reviewed?.address.absoluteString == "https://example.invalid/art?a=1")
        precondition(reviewed?.source == .plain(plain.body) && store.copyableChatText(plain) == plain.body)
        precondition(store.webLink(for: embedded.key) == nil)
        precondition(store.webLink(for: .init(threadID: "unrelated", serverOrLocalID: plain.id)) == nil)
        for invalid in ["www.example.invalid", "https://example.invalid\nother", "https://example.invalid/\u{202e}text",
                        "https://name@example.invalid/x", "xiaomei-local://link/v1/123"] {
            precondition(ChatWebLink.plainAddress(invalid) == nil, invalid)
        }
        let wrong = await store.sendLink(draft, to: "peer", confirmedRecipient: "elsewhere", using: driver)
        disk.blocked = true
        let unwritten = await store.sendLink(draft, to: "peer", confirmedRecipient: "peer", using: driver)
        disk.blocked = false
        precondition(!wrong && !unwritten && driver.calls == 0)

        let sent = await store.sendLink(draft, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)
        let local = store.history("peer").first { $0.delivery?.phase == .accepted }!
        precondition(store.link(for: local.key) == draft)
        precondition(store.webLink(for: local.key)?.source == .card(draft))
        var same = draft
        same.thumbnailURL = nil
        let sync = ChatMessage(id: local.serviceKey.serverOrLocalID, threadID: "peer", body: "链接卡片",
                               outgoing: true, timestamp: 2, attachedLink: same)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [sync], deferred: [])
        }
        precondition(store.history("peer").filter { $0.attachedLink != nil }.map(\.key) == [sync.key])
        precondition(store.quoteOriginal(sync.key) == nil)
        precondition(store.recallTarget(sync.key) != nil)

        driver.outcome = .needsReview
        let uncertain = await store.sendLink(draft, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(uncertain && driver.calls == 2)
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(reopened.history("peer").contains { $0.delivery?.phase == .needsReview })
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [sync.key, plain.key])
        }
        precondition(reopened.link(for: sync.key) == nil && reopened.link(for: local.key) == nil)
        precondition(reopened.webLink(for: plain.key) == nil && reopened.webLink(for: sync.key) == nil)
        print("Link checks passed: web URL validation, durable scope, sync echo, uncertain send and recall.")
    }
}
