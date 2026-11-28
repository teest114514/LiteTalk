import Foundation

private final class ArchiveDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor
@main
private enum LocalArchiveReaderChecks {
    static func main() async throws {
        let store = DemoStore(liveAccount: "fixture_owner", disk: ArchiveDisk())
        let first = "fixture_one", second = "fixture_two", excluded = "fixture_private"
        func row(_ id: String, _ thread: String, _ note: String, _ date: Double) -> ChatMessage {
            .init(id: id, threadID: thread, body: note, outgoing: false, timestamp: date)
        }
        let a = row("2301", first, "Café first", 400)
        let b = row("2301", second, "Café second", 300)
        let c = row("2302", first, "Café earlier", 200)
        let secret = row("2301", excluded, "Café SECRET", 500)
        var attachment = row("2300", second, "文件", 100)
        attachment.attachedFile = .init(name: "private-name.txt", byteCount: 33, protectedPacket: Data([9, 3]))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [a, b, c, secret, attachment], deferred: [])
        }
        precondition(store.rememberContact(.init(id: first, displayName: "North Room", alias: "fixture_alias"), requested: first))
        let baseline = store.snapshot
        precondition(LocalArchiveReader(store: store, threads: []) { true } == nil)
        precondition(LocalArchiveReader(store: store, threads: [first, "absent"]) { true } == nil)
        precondition(LocalArchiveReader(store: store, threads: [first]) { false } == nil)
        var active = true
        let archive = try required(LocalArchiveReader(store: store, threads: [first, second]) { active })
        let narrow = try required(LocalArchiveReader(store: store, threads: [first]) { true })
        let threadPage = try archive.threads(query: "fixture_alias")
        let firstToken = try required(threadPage.items.first?.id)
        precondition(threadPage.items.map(\.title) == ["North Room"] && archive.threadCount == 2)
        let firstHistory = try await archive.readMessages(query: nil, threadId: firstToken)
        precondition(firstHistory.items.map(\.record.body) == ["Café first", "Café earlier"])
        do {
            _ = try await archive.readMessages(query: nil)
            preconditionFailure("history without a thread should not be admitted")
        } catch LocalArchiveReader.Issue.invalidQuery {}
        try fail(.unknownThread) { _ = try narrow.history(threadId: firstToken) }
        try fail(.unknownThread) { _ = try archive.history(threadId: excluded) }

        let firstPage = try await archive.readMessages(query: "  cafe  ", limit: 1)
        let cursor = try required(firstPage.nextCursor)
        let id = try required(firstPage.items.first?.id)
        precondition(firstPage.coverage == "local_only" && firstPage.items.map(\.record.body) == ["Café first"])
        let exact = try archive.message(id)
        precondition(exact.record.body == "Café first" && archive.original(id)?.1 == a.key)
        precondition(archive.preparePreview(id) == nil)
        try fail(.unavailableMessage) { _ = try narrow.message(id) }
        try fail(.unavailableMessage) { _ = try archive.media("2301") }
        try fail(.invalidCursor) { _ = try archive.search("first", cursor: cursor) }
        try fail(.invalidCursor) { _ = try archive.search("cafe", threadId: firstToken, cursor: cursor) }
        try fail(.invalidCursor) { _ = try archive.threads(cursor: cursor) }
        try fail(.invalidCursor) { _ = try narrow.search("cafe", cursor: cursor) }
        do {
            _ = try await narrow.readMessages(query: "cafe", cursor: cursor)
            preconditionFailure("cross-grant cursor entered background lookup")
        } catch LocalArchiveReader.Issue.invalidCursor {}
        var checks = 0
        var expireDuringRead = false
        let expiring = try required(LocalArchiveReader(store: store, threads: [first, second]) {
            guard expireDuringRead else { return true }
            checks += 1
            return checks < 3
        })
        expireDuringRead = true
        do {
            _ = try await expiring.readMessages(query: "cafe")
            preconditionFailure("expired scope returned a page")
        } catch LocalArchiveReader.Issue.scope {}
        precondition(checks >= 3)
        let file = try required(try archive.search("文件").items.first)
        let fileStatus = try archive.media(file.id)
        precondition(fileStatus.state == .offered)
        precondition(file.previewKind == .file)
        let preview = try required(archive.preparePreview(file.id))
        precondition(preview.key == attachment.key && preview.kind == .file)
        precondition(archive.permitsPreview(preview))
        precondition(narrow.preparePreview(file.id) == nil && !narrow.permitsPreview(preview))
        let laterGrant = try required(LocalArchiveReader(store: store, threads: [first, second]) { true })
        precondition(!laterGrant.permitsPreview(preview) && laterGrant.preparePreview(file.id) == nil)
        let visibleMessage = String(decoding: try JSONEncoder().encode(file), as: UTF8.self)
        precondition(!visibleMessage.contains("private-name") && !visibleMessage.contains("protectedPacket"))
        precondition(archive.visibleOrigins([id, file.id, "2301"]).count == 2)
        let projection = String(decoding: try JSONEncoder().encode(fileStatus), as: UTF8.self)
        precondition(!projection.contains("private-name") && !projection.contains("protectedPacket"))
        precondition(store.snapshot == baseline, "Read operations must not mutate the inbox or unread state")

        let arrival = row("2305", first, "Café new older insert", 150)
        let newThread = row("2306", "fixture_new", "Café outside frozen scope", 900)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [arrival, newThread], deferred: [], recalls: [b.serviceKey])
        }
        let continued = try await archive.readMessages(query: "cafe", cursor: cursor)
        precondition(continued.items.map(\.record.body) == ["Café earlier"])
        precondition(continued.sourceGeneration == firstPage.sourceGeneration && continued.nextCursor == nil)
        let fresh = try await archive.readMessages(query: "cafe")
        precondition(fresh.items.map(\.record.body) == ["Café first", "Café earlier", "Café new older insert"])
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [attachment.serviceKey])
        }
        precondition(!archive.permitsPreview(preview) && archive.preparePreview(file.id) == nil)
        let recalled = try archive.media(file.id)
        precondition(recalled.state == .recalled)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], contactRemovals: [second])
        }
        precondition(archive.scopeRevision == [first])
        precondition(archive.visibleOrigins([id, file.id]).keys.contains(id))
        precondition(archive.visibleOrigins([file.id]).isEmpty)
        try fail(.unavailableMessage) { _ = try archive.media(file.id) }
        active = false
        precondition(!archive.permitsPreview(preview))
        try fail(.scope) { _ = try archive.threads() }
        try fail(.scope) { _ = try archive.message(id) }
        narrow.revoke()
        try fail(.scope) { _ = try narrow.search("cafe") }
        try await checkConversationMedia()
        print("Archive and media shelf checks passed: exact scope, filters, paging, recall, and read-only previews.")
    }

    private static func checkConversationMedia() async throws {
        let account = "media_fixture"
        let chat = "selected_thread"
        let outside = "outside_thread"
        let store = DemoStore(liveAccount: account, disk: ArchiveDisk())
        let text = ChatMessage(id: "20", threadID: chat, body: "private unrelated text", outgoing: false, timestamp: 600)
        var pdf = ChatMessage(id: "19", threadID: chat, body: "文件", outgoing: false, timestamp: 500)
        pdf.attachedFile = .init(name: "Field Report.pdf", byteCount: 1024, protectedPacket: Data([2, 8]))
        var image = ChatMessage(id: "18", threadID: chat, body: "图片", outgoing: true, timestamp: 400)
        image.attachedImage = .init(variants: [.thumbnail], protectedPacket: Data([4, 7]))
        var link = ChatMessage(id: "17", threadID: chat, body: "链接卡片", outgoing: false, timestamp: 300)
        link.attachedLink = .init(kind: .link, title: "Local reference", summary: nil,
                                  url: "https://example.invalid/article", source: nil, durationSeconds: nil)
        var hidden = ChatMessage(id: pdf.id, threadID: outside, body: "文件", outgoing: false, timestamp: 700)
        hidden.attachedFile = .init(name: "outside.pdf", byteCount: 700, protectedPacket: Data([6]))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [text, pdf, image, link, hidden], deferred: [])
        }
        let snapshot = store.snapshot
        var observed = 0
        var active = true
        let narrow = try required(LocalArchiveReader(store: store, threads: [chat], observeMedia: { _ in
            observed += 1; return .init()
        }) { active })
        let broad = try required(LocalArchiveReader(store: store, threads: [chat, outside]) { true })
        try fail(.unknownThread) { _ = try narrow.conversationMedia(in: outside, filter: .all) }
        try fail(.unknownThread) { _ = try broad.conversationMedia(in: chat, filter: .all) }
        let first = try narrow.conversationMedia(in: chat, filter: .all, limit: 1)
        let cursor = try required(first.nextCursor)
        let file = try required(first.items.first)
        precondition(first.coverage == "local_only" && file.filter == .file && file.title == "Field Report.pdf")
        precondition(narrow.original(file.id)?.1 == pdf.key)
        precondition(narrow.preparePreview(file.id)?.key == pdf.key && broad.preparePreview(file.id) == nil)
        try fail(.invalidCursor) { _ = try narrow.conversationMedia(in: chat, filter: .image, cursor: cursor) }
        try fail(.invalidCursor) { _ = try narrow.conversationMedia(in: chat, filter: .all, query: "pdf", cursor: cursor) }
        let report = try narrow.conversationMedia(in: chat, filter: .file, query: "field report")
        let reference = try narrow.conversationMedia(in: chat, filter: .link, query: "example.invalid")
        precondition(report.items.first?.id == file.id && reference.items.first?.title == "Local reference")
        precondition(reference.items.first?.previewKind == nil)
        let projection = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        precondition(!projection.contains("protectedPacket") && !projection.contains("private unrelated text"))
        precondition(observed == 0 && store.snapshot == snapshot)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [pdf.key, image.key])
        }
        precondition(narrow.preparePreview(file.id) == nil && narrow.visibleOrigins([file.id]).isEmpty)
        let next = try narrow.conversationMedia(in: chat, filter: .all, cursor: cursor)
        precondition(next.items.map(\.filter) == [.link] && next.nextCursor == nil)
        active = false
        try fail(.scope) { _ = try narrow.conversationMedia(in: chat, filter: .all) }
    }

    private static func required<T>(_ value: T?) throws -> T {
        guard let value else { throw LocalArchiveReader.Issue.invalidQuery }
        return value
    }

    private static func fail(_ expected: LocalArchiveReader.Issue, _ operation: () throws -> Void) throws {
        do {
            try operation()
            preconditionFailure("Expected \(expected)")
        } catch let issue as LocalArchiveReader.Issue {
            precondition(issue == expected)
        }
    }
}
