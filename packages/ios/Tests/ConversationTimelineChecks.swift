import Foundation

private final class TimelineDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor @main
private enum ConversationTimelineChecks {
    static func main() async throws {
        let thread = "fixture_chat"
        let rows = (1...145).map { message($0, thread: thread) }
        checkTimeline(rows)
        try checkPreferences(rows, thread: thread)
        try await checkInboxIntegration(rows, thread: thread)
        await checkHistoryCache(thread: thread)
        print("Conversation timeline checks passed: 60-message paging, sorted cache reuse and invalidation, exact resume, account isolation and recall.")
    }

    private static func checkTimeline(_ rows: [ChatMessage]) {
        let latest = rows.last!.key
        let added = message(146, thread: latest.threadID)
        var timeline = ConversationTimeline()
        precondition(timeline.start(in: rows) == 85)
        timeline.open(rows, focus: nil)
        precondition(timeline.initialized && timeline.firstShown == rows[85].key)
        precondition(timeline.start(in: rows + [added]) == 85)
        precondition(timeline.revealOlder(in: rows) == rows[85].key)
        precondition(timeline.start(in: rows) == 25)
        precondition(timeline.revealOlder(in: rows) == rows[25].key)
        precondition(timeline.start(in: rows) == 0 && timeline.revealOlder(in: rows) == nil)

        var focused = ConversationTimeline()
        focused.open(rows, focus: rows[40].key)
        precondition(focused.start(in: rows) == 20)
        focused.include(.init(threadID: "foreign", serverOrLocalID: rows[0].id), in: rows)
        precondition(focused.start(in: rows) == 20)
        focused.include(rows[1].key, in: rows)
        precondition(focused.start(in: rows) == 0)
        precondition(timeline.start(in: Array(rows[1...])) == 84) // Missing first row falls back to one page.

        var edge = ConversationTimelineEdge()
        edge.record(.init(latest: latest, near: false))
        precondition(!edge.nearLatest && !edge.shouldFollow(from: latest))
        edge.record(.init(latest: latest, near: true))
        edge.record(.init(latest: added.key, near: false))
        precondition(edge.shouldFollow(from: latest)) // New layout arrived before the append observer.
        precondition(!edge.shouldFollow(from: added.key))
        edge.record(.init(latest: added.key, near: true))
        edge.holdForJump()
        precondition(!edge.nearLatest && !edge.shouldFollow(from: added.key))
        edge.finishedJump()
        precondition(edge.nearLatest && edge.shouldFollow(from: added.key))
    }

    private static func checkPreferences(_ rows: [ChatMessage], thread: String) throws {
        let disk = TimelineDisk()
        let account = "fixture_account"
        var preferences = try ConversationReadingPositions.load(account: account, from: disk)
        let anchor = rows[32].key
        preferences.remember(anchor, for: thread)
        preferences.remember(.init(threadID: "wrong", serverOrLocalID: "8452"), for: thread)
        preferences.remember(.init(threadID: thread, serverOrLocalID: "local-queued"), for: thread)
        try preferences.save(to: disk)

        let reopened = try ConversationReadingPositions.load(account: account, from: disk)
        precondition(reopened.anchor(for: thread, in: rows, recalled: []) == anchor)
        precondition(reopened.anchor(for: "different", in: rows, recalled: []) == nil)
        precondition(reopened.anchor(for: thread, in: Array(rows.suffix(30)), recalled: []) == nil)
        precondition(reopened.anchor(for: thread, in: rows, recalled: [anchor]) == nil)
        precondition((try? ConversationReadingPositions.load(account: "other", from: disk)) == nil)

        for i in 1...130 {
            let peer = "new_\(i)"
            preferences.remember(message(i, thread: peer).key, for: peer)
        }
        precondition(preferences.keys.count == 128 && preferences.keys.last?.threadID == "new_3")
    }

    private static func checkInboxIntegration(_ rows: [ChatMessage], thread: String) async throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("timeline-check-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = DiskInbox(url: dir.appendingPathComponent("inbox.json"))
        let account = "fixture_account"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: rows, deferred: [])
        }
        precondition(store.history(thread).count == rows.count)
        let anchor = rows[4].key
        let data = try disk.load()
        store.rememberConversationReadingAnchor(anchor, in: thread)
        let inboxAfterPreference = try disk.load()
        precondition(inboxAfterPreference == data) // Updating UI position doesn't touch messages, unread or queued sends.
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.conversationReadingAnchor(in: thread, history: reopened.history(thread)) == anchor)
        let foreign = DemoStore(liveAccount: "different", disk: disk)
        precondition(foreign.conversationReadingAnchor(in: thread, history: rows) == nil)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [anchor])
        }
        precondition(reopened.conversationReadingAnchor(in: thread, history: reopened.history(thread)) == nil)
        let otherAnchor = rows[5].key
        reopened.rememberConversationReadingAnchor(otherAnchor, in: thread)
        precondition(reopened.conversationReadingAnchor(in: thread, history: reopened.history(thread)) == otherAnchor)
        reopened.rememberConversationReadingAnchor(nil, in: thread)
        precondition(reopened.conversationReadingAnchor(in: thread, history: reopened.history(thread)) == nil)
    }

    private static func checkHistoryCache(thread: String) async {
        let store = DemoStore(liveAccount: "fixture_account", disk: TimelineDisk())
        let older = message(1, thread: thread)
        let latest = message(3, thread: thread)
        let other = message(3, thread: "other_fixture_chat")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [latest, other, older], deferred: [])
        }
        let cached = store.history(thread)
        let otherCached = store.history(other.threadID)
        precondition(cached == [older, latest] && otherCached == [other])
        precondition(store.conversationListing("", categories: []).latest[thread] == latest)
        precondition(LocalMentionIndex.sharesRows(cached, store.history(thread)))
        store.markRead(thread)
        precondition(LocalMentionIndex.sharesRows(cached, store.history(thread)))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [])
        }
        precondition(LocalMentionIndex.sharesRows(cached, store.history(thread)))
        let middle = message(2, thread: thread)
        let newer = message(4, thread: thread)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [newer, middle], deferred: [])
        }
        precondition(store.history(thread) == [older, middle, latest, newer])
        precondition(LocalMentionIndex.sharesRows(otherCached, store.history(other.threadID)))
        precondition(store.conversationListing("", categories: []).latest[thread]?.date == newer.date)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], recalls: [latest.key])
        }
        precondition(store.isRecalled(latest.key))
        precondition(store.history(thread).first(where: { $0.key == latest.key })?.body != latest.body)
        precondition(LocalMentionIndex.sharesRows(otherCached, store.history(other.threadID)))
        precondition(store.history(other.threadID) == [other]) // The same service ID in another thread is unaffected.
    }

    private static func message(_ i: Int, thread: String) -> ChatMessage {
        .init(id: String(1000 + i), threadID: thread, body: "Fixture", outgoing: false, timestamp: Double(i))
    }
}
