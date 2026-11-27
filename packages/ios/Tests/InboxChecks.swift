import Foundation

private final class MemoryInbox: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

private final class InterruptedFixture: SyncPacketSource {
    private let fixture = FixturePacketSource()
    var account: String { fixture.account }
    var failAt: Int? = 3
    private var calls = 0

    func packet(since cursor: [UInt8]) throws -> Data {
        calls += 1
        if calls == failAt { return Data([0x80]) }
        return try fixture.packet(since: cursor)
    }
}

private func expect(_ result: @autoclosure () -> Bool, _ reason: String) {
    if !result() { fatalError(reason) }
}

@main
private enum InboxChecks {
    static func main() throws {
        let disk = MemoryInbox()
        let src = InterruptedFixture()
        let store = DemoStore(source: src, disk: disk)
        expect(store.syncedMessageCount == 6, "seed page should project six rows")
        expect(store.unreadCount == 0, "seed is initially read")
        let start = store.snapshot
        let startBits = disk.bytes
        store.refresh()
        expect(store.status == .failed, "second page corruption should fail")
        expect(store.snapshot == start && disk.bytes == startBits, "failed sync must not persist first page")

        disk.rejectWrites = true
        store.refresh()
        expect(store.status == .failed, "failed disk must be visible")
        expect(store.snapshot == start && disk.bytes == startBits, "disk failure must not advance cursor")

        disk.rejectWrites = false
        store.refresh()
        expect(store.status == .updated(10) && store.syncedMessageCount == 16, "ten added, duplicate not shown")
        expect(store.snapshot.messages.filter { $0.id == "1007" }.count == 2, "same ID is valid in distinct chats")
        expect(store.unread(in: "demo_lin") == 1 && store.unread(in: "demo_book@chatroom") == 1, "unread is per thread")
        expect(store.snapshot.deferred.first?.kind == 4096, "unknown bytes journaled")
        expect(store.matchingChats("集合地点").map(\.id) == ["demo_lin"], "search uses synced messages")
        let savedCards = store.history("demo_notes").suffix(2)
        expect(savedCards.first?.attachedContact?.headline == "林小画", "shows offline shared contact")
        expect(savedCards.last?.attachedLocation?.headline == "周末展览集合点", "shows offline pin")
        expect(store.matchingChats("周末展览集合点").map(\.id) == ["demo_notes"], "search uses pin labels")
        expect(store.matchingChats("demo_painter").map(\.id) == ["demo_notes"], "search uses contact IDs")
        let quote = store.history("demo_lin").first(where: { $0.id == "1010" })!
        expect(store.preview(for: quote) == .available("1007", "我把集合地点发在这里了。"), "quote resolves only from stored target")
        expect(store.history("demo_notes").first { $0.id == "1006" }?.body == "消息已撤回", "recognized recall redacts cached body")
        let picture = MessageKey(threadID: "demo_notes", serverOrLocalID: "1012")
        expect(store.picture(for: picture)?.variants == [.standard], "image projected without downloading")
        let preview = try store.demoPicture(for: picture, variant: .standard)
        expect(preview.starts(with: [0xff, 0xd8]), "demo preview is JPEG")
        expect(store.matchingChats("整理这周的笔记").isEmpty, "recalled contents are not searchable")
        store.refresh()
        expect(store.status == .caughtUp && store.unreadCount == 2, "replay is idempotent")
        expect(!store.appendLocal("hi", to: "not-a-thread"), "unknown recipient rejected")
        expect(store.appendLocal(" 本机草稿 ", to: "demo_yu"), "known recipient accepts offline draft")
        store.markRead("demo_lin")
        store.togglePin("demo_notes")

        let afterLaunch = DemoStore(source: FixturePacketSource(), disk: disk)
        expect(afterLaunch.history("demo_yu").last?.body == "本机草稿", "local reply persisted")
        expect(afterLaunch.unreadCount == 1 && afterLaunch.isPinned("demo_notes"), "inbox preferences persisted")
        expect(afterLaunch.matchingChats("").first?.id == "demo_notes", "pin sorts first")
        expect(afterLaunch.snapshot.deferred == store.snapshot.deferred, "unhandled commands survive reload")
        afterLaunch.reset()
        expect(afterLaunch.syncedMessageCount == 16 && afterLaunch.history("demo_yu").count == 1, "reset clears only local entries")

        let broken = MemoryInbox()
        broken.bytes = Data("not a checkpoint".utf8)
        let corrupted = DemoStore(source: FixturePacketSource(), disk: broken)
        corrupted.refresh()
        expect(corrupted.status == .failed, "invalid checkpoint fails closed")
        expect(!corrupted.appendLocal("hi", to: "demo_yu"), "unreadable checkpoint cannot be overwritten")
        expect(broken.bytes == Data("not a checkpoint".utf8), "invalid bytes are preserved")

        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("xiaomei-tests-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = DiskInbox(url: base.appendingPathComponent("checkpoint.json"))
        let before = try file.load()
        expect(before == nil, "missing checkpoint should bootstrap")
        let real = DemoStore(source: FixturePacketSource(), disk: file)
        real.refresh()
        let reopened = DemoStore(source: FixturePacketSource(), disk: file)
        expect(reopened.snapshot == real.snapshot && reopened.syncedMessageCount == 16, "atomic disk checkpoint survives reopen")
        print("Inbox checks passed: bootstrap, pagination, replay, unread/pin, restart, corrupt page, write failure, corrupt cache.")
    }
}
