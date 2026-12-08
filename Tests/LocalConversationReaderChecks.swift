import Foundation

private final class ReaderDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class DraftQuoteDriver: TextSubmissionDriver {
    let account = "fixture_owner"
    var submissions: [TextSubmission] = []
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        submissions.append(intent)
        return .simulated
    }
}

@MainActor
@main
private enum LocalConversationReaderChecks {
    static func main() async throws {
        let firstThread = "fixture_first", secondThread = "fixture_second"
        let store = DemoStore(liveAccount: "fixture_owner", disk: ReaderDisk())
        func text(_ id: String, _ thread: String, _ body: String, _ time: Double) -> ChatMessage {
            .init(id: id, threadID: thread, body: body, outgoing: false, timestamp: time)
        }
        let newest = text("2301", firstThread, "Friday café", 301)
        let older = text("2300", firstThread, String(repeating: "中", count: 400), 300)
        let foreign = text("2301", secondThread, "Foreign secret", 304)
        let group = "fixture_room@chatroom"
        var member = text("2401", group, "group_member:\nReview date", 306)
        member.groupSenderID = "group_member"
        var attachment = text("2299", firstThread, "合并转发", 299)
        attachment.attachedForward = .init(title: "Private metadata", summary: nil, transcript: "Private payload",
                                           truncated: false, locatorHash: nil, protectedPacket: nil)
        let secretFile = AttachedFile(name: "private-title.txt", byteCount: 32, protectedPacket: Data([17, 9, 22]))
        var fileRow = text("2298", firstThread, "文件", 298)
        fileRow.attachedFile = secretFile
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [newest, older, foreign, attachment, fileRow, member], deferred: [])
        }
        let before = store.snapshot
        var allowed = true
        var lookupCount = 0
        var observation = LocalMediaStatus.Observation()
        let reader = LocalConversationReader(store: store, thread: firstThread, observeMedia: { row in
            lookupCount += 1
            return row.key == fileRow.key ? observation : .init()
        }) { allowed }
        let other = LocalConversationReader(store: store, thread: secondThread) { true }
        let focused = try unwrap(reader.replySeed(for: older.key))
        precondition(focused.incoming.bodyTruncated && focused.incoming.body.hasPrefix("中"))
        let focusedDraft = try unwrap(reader.replyDraft("Got it.", for: focused))
        precondition(focusedDraft.source == older.key)
        precondition(other.replySeed(for: older.key) == nil && reader.replySeed(for: foreign.key) == nil)
        precondition(reader.replySeed(for: fileRow.key) == nil)
        let absent = MessageKey(threadID: firstThread, serverOrLocalID: "5555")
        precondition(reader.replySeed(for: absent) == nil)
        let page = try await reader.readPage(query: nil, limit: 1)
        let next = try unwrap(page.nextCursor)
        let id = try unwrap(page.messages.first?.id)
        let exact = try reader.message(id)
        precondition(page.coverage == "local_only" && exact.body == "Friday café")
        let seed = try unwrap(reader.replySeed(id))
        let draft = try unwrap(reader.replyDraft("  Friday works for me.  ", for: seed))
        precondition(draft.body == "Friday works for me." && draft.source == newest.key)
        precondition(draft.quote == nil && draft.permitsQuote(nil, in: store, thread: firstThread))
        let quoted = try unwrap(reader.replyDraft("Friday works for me.", for: seed, includeQuote: true))
        precondition(quoted.quote == store.quoteOriginal(newest.key))
        precondition(quoted.permitsQuote(newest.key, in: store, thread: firstThread))
        precondition(!quoted.permitsQuote(older.key, in: store, thread: firstThread))
        precondition(!quoted.permitsQuote(foreign.key, in: store, thread: firstThread))
        precondition(!quoted.permitsQuote(nil, in: store, thread: firstThread))
        precondition(quoted.removingQuote().permitsQuote(nil, in: store, thread: firstThread))
        let groupReader = LocalConversationReader(store: store, thread: group) { true }
        let groupSeed = try unwrap(groupReader.replySeed(for: member.key))
        precondition(groupReader.replyDraft("Got it.", for: groupSeed, includeQuote: true) == nil)
        precondition(draft.canFill("", hasContext: false, in: store, thread: firstThread))
        precondition(!draft.canFill("my existing draft", hasContext: false, in: store, thread: firstThread))
        precondition(!draft.canFill("", hasContext: true, in: store, thread: firstThread))
        precondition(!draft.canFill("", hasContext: false, in: store, thread: secondThread))
        let differentStore = DemoStore(liveAccount: "fixture_other", disk: ReaderDisk())
        precondition(!draft.canFill("", hasContext: false, in: differentStore, thread: firstThread))
        precondition(other.replyDraft("different thread", for: seed) == nil)
        let anotherReader = LocalConversationReader(store: store, thread: firstThread) { true }
        precondition(anotherReader.replyDraft("different session", for: seed) == nil)
        for bad in ["", "@所有人 注意", "＠ｅｖｅｒｙｏｎｅ", "bad\u{202E}text", "bad\u{0000}text", String(repeating: "长", count: 700)] {
            precondition(reader.replyDraft(bad, for: seed) == nil)
        }
        precondition(LocalReplyDraft.checkedBody("第一行\n第二行") == "第一行\n第二行")
        try ensure(.unavailableMessage) { _ = try other.message(id) }
        try ensure(.unavailableMessage) { _ = try reader.message(foreign.id) }
        try ensure(.invalidCursor) { _ = try other.history(cursor: next) }
        try ensure(.invalidCursor) { _ = try reader.search("Friday", cursor: next) }
        try ensure(.invalidQuery) { _ = try reader.history(limit: 51) }
        try ensure(.invalidQuery) { _ = try reader.search(String(repeating: "字", count: 90)) }

        let results = try await reader.readPage(query: "  Cafe  ")
        precondition(results.messages.map(\.id) == [id] && results.sourceGeneration == page.sourceGeneration)
        var checks = 0
        let expiring = LocalConversationReader(store: store, thread: firstThread) {
            checks += 1
            return checks < 3
        }
        do {
            _ = try await expiring.readPage(query: "Cafe")
            preconditionFailure("Revoked reader returned a pending page")
        } catch LocalConversationReader.Issue.expiredScope {}
        precondition(checks >= 3)
        let omitted = try reader.search("Private")
        precondition(omitted.messages.isEmpty)
        let more = try reader.history(limit: 2, cursor: next)
        precondition(more.messages.map(\.kind) == ["text", "forwarded"])
        precondition(more.messages.first?.bodyTruncated == true && (more.messages.first?.body.utf8.count ?? 0) <= 640)
        let output = String(decoding: try JSONEncoder().encode(more), as: UTF8.self)
        precondition(!output.contains("Private") && !output.contains(firstThread) && !output.contains("serverId"))
        precondition(more.messages.allSatisfy { UUID(uuidString: $0.id) != nil })
        precondition(!store.isLocalReadRecord(text("local-draft", firstThread, "unsent draft", 305)))

        let filePage = try reader.search("文件")
        let fileID = try unwrap(filePage.messages.first?.id)
        precondition(reader.replySeed(fileID) == nil)
        let offered = try reader.media(fileID)
        precondition(offered.state == .offered && offered.copies.map(\.variant) == [.file])
        let previousLookups = lookupCount
        try ensure(.unavailableMessage) { _ = try reader.media(foreign.id) }
        try ensure(.unavailableMessage) { _ = try other.media(fileID) }
        precondition(lookupCount == previousLookups)
        observation.queued = [.file]
        observation.ready = [.originalVideo] // No unrelated cache variant can win.
        let queued = try reader.media(fileID)
        precondition(queued.state == .queued && queued.copies.count == 1)
        let item = AutomaticMediaItem(key: fileRow.key, offer: .file(secretFile))
        var activity = AutomaticMediaActivity()
        activity.begin(item)
        activity.report(16, for: item)
        precondition(activity.rows(for: fileRow.key, matching: { _ in false }).isEmpty)
        let active = try unwrap(activity.rows(for: fileRow.key, matching: { $0 == item }).first)
        observation.activity[.file] = active.phase
        let receiving = try reader.media(fileID)
        precondition(receiving.state == .downloading && receiving.copies.first?.bytes == 16 &&
                     receiving.copies.first?.total == 32)
        activity.report(32, for: item)
        observation.activity[.file] = activity.active?.phase
        let verifying = try reader.media(fileID)
        precondition(verifying.state == .verifying, "Byte completion isn't cache verification")
        observation.ready.insert(.file)
        let ready = try reader.media(fileID)
        precondition(ready.state == .ready)
        let encodedMedia = String(decoding: try JSONEncoder().encode(ready), as: UTF8.self)
        precondition(!encodedMedia.contains("private-title") && !encodedMedia.contains("protectedPacket") &&
                     !encodedMedia.contains("path") && !encodedMedia.contains("bytes"))
        precondition(store.snapshot == before, "A local read must not alter unread state, sync or projection")

        let driver = DraftQuoteDriver()
        let sent = try unwrap(store.enqueueText(quoted.body, to: firstThread, quoting: quoted.quote?.key))
        let delivered = await store.submitText(sent, confirmedRecipient: firstThread, using: driver)
        precondition(delivered && driver.submissions.count == 1)
        precondition(driver.submissions.first?.quote == quoted.quote && driver.submissions.first?.mentions.isEmpty == true)
        let held = try unwrap(store.enqueueText("Keep this quote", to: firstThread, quoting: quoted.quote?.key))
        let incoming = text("2302", firstThread, "New arrival", 500)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [incoming], deferred: [], recalls: [newest.serviceKey])
        }
        try ensure(.unavailableMessage) { _ = try reader.message(id) }
        precondition(reader.replyDraft("late", for: seed) == nil)
        precondition(reader.replySeed(for: newest.key) == nil)
        precondition(!draft.stillApplies(in: store, thread: firstThread))
        precondition(!quoted.permitsQuote(newest.key, in: store, thread: firstThread))
        let submitted = await store.submitText(held, confirmedRecipient: firstThread, using: driver)
        precondition(!submitted && driver.submissions.count == 1)
        precondition(store.snapshot.messages.first(where: { $0.key == held })?.delivery?.phase == .notSubmitted)
        let afterRecall = try await reader.readPage(query: nil, limit: 2, cursor: next)
        precondition(afterRecall.messages.map(\.id) == more.messages.map(\.id))
        let latest = try reader.history(limit: 1)
        precondition(latest.messages.first?.body == "New arrival")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [fileRow.serviceKey])
        }
        let beforeRecallLookup = lookupCount
        let recalled = try reader.media(fileID)
        precondition(recalled.state == .recalled && recalled.copies.isEmpty && lookupCount == beforeRecallLookup)
        allowed = false
        precondition(reader.replySeed(for: older.key) == nil)
        try ensure(.expiredScope) { _ = try reader.history() }
        try ensure(.expiredScope) { _ = try reader.media(fileID) }
        other.revoke()
        try ensure(.expiredScope) { _ = try other.search("secret") }
        print("Draft quote opt-in, exact account/thread scope, group sender guard, outbox and recall checks passed.")
        try await checkCalendarDay()
    }

    private static func checkCalendarDay() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try unwrap(TimeZone(identifier: "America/Los_Angeles"))
        let selected = try unwrap(calendar.date(from: .init(year: 2024, month: 3, day: 10, hour: 12)))
        let day = try unwrap(LocalConversationDay(selected, calendar: calendar))
        let tomorrow = try unwrap(LocalConversationDay(day.end, calendar: calendar))
        precondition(day.end.timeIntervalSince(day.start) == 23 * 3600)
        precondition(!day.contains(day.start.addingTimeInterval(-1)) && day.contains(day.start))
        precondition(!day.contains(day.end) && tomorrow.contains(day.end))

        let thread = "fixture_first", other = "fixture_second"
        let store = DemoStore(liveAccount: "fixture_owner", disk: ReaderDisk())
        func row(_ id: String, _ body: String, _ date: Date, in peer: String = thread) -> ChatMessage {
            .init(id: id, threadID: peer, body: body, outgoing: false, timestamp: date.timeIntervalSince1970)
        }
        let start = row("102", "Café 开始", day.start)
        let late = row("104", "Café 同一天", day.end.addingTimeInterval(-1))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                row("101", "Café 前一天", day.start.addingTimeInterval(-1)),
                start,
                row("103", "另一条", selected),
                late,
                row("105", "Café 后一天", day.end),
                row(late.id, "Café 另一会话", late.date, in: other)
            ], deferred: [])
        }
        let before = store.snapshot
        let reader = LocalConversationReader(store: store, thread: thread) { true }
        let otherReader = LocalConversationReader(store: store, thread: other) { true }
        let first = try await reader.readPage(query: "  cafe  ", day: day, limit: 1)
        let cursor = try unwrap(first.nextCursor)
        precondition(first.messages.map(\.body) == ["Café 同一天"])
        let rest = try await reader.readPage(query: "cafe", day: day, limit: 1, cursor: cursor)
        precondition(rest.messages.map(\.body) == ["Café 开始"] && rest.nextCursor == nil)
        try ensure(.invalidCursor) { _ = try reader.browseDay(tomorrow, matching: "cafe", cursor: cursor) }
        try ensure(.invalidCursor) { _ = try reader.browseDay(day, matching: "另一条", cursor: cursor) }
        try ensure(.invalidCursor) { _ = try reader.search("cafe", cursor: cursor) }
        try ensure(.invalidCursor) { _ = try otherReader.browseDay(day, matching: "cafe", cursor: cursor) }
        do {
            _ = try await reader.readPage(query: "cafe", day: tomorrow, cursor: cursor)
            preconditionFailure("Cursor accepted under a different date filter")
        } catch LocalConversationReader.Issue.invalidCursor {}
        let unfiltered = try reader.history(limit: 1)
        try ensure(.invalidCursor) { _ = try reader.browseDay(day, cursor: unfiltered.nextCursor) }
        let onlyDate = try reader.browseDay(day)
        precondition(onlyDate.messages.map(\.body) == ["Café 同一天", "另一条", "Café 开始"])
        let nextDay = try reader.browseDay(tomorrow)
        precondition(nextDay.messages.map(\.body) == ["Café 后一天"])
        precondition(store.snapshot == before, "Browsing must not change unread state or the sync cursor.")

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [late.key])
        }
        let afterRecall = try await reader.readPage(query: "cafe", day: day)
        precondition(afterRecall.messages.map(\.body) == ["Café 开始"])
        let recalledID = try unwrap(first.messages.first?.id)
        try ensure(.unavailableMessage) { _ = try reader.message(recalledID) }
        reader.revoke()
        try ensure(.expiredScope) { _ = try reader.browseDay(day) }
        print("Local conversation day checks passed: DST/midnight bounds, query and cursor isolation, recall, unchanged inbox.")
    }

    private static func ensure(_ expected: LocalConversationReader.Issue, using block: () throws -> Void) throws {
        do {
            try block()
            preconditionFailure("Expected \(expected)")
        } catch let error as LocalConversationReader.Issue {
            precondition(error == expected)
        }
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw LocalConversationReader.Issue.invalidCursor }
        return value
    }
}
