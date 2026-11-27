import Foundation

private final class StickerDisk: InboxPersistence {
    var bytes: Data?
    var denyWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class StickerDriver: StickerSubmissionDriver {
    let account: String
    let disk: StickerDisk
    var calls = 0
    var failReceipt = false

    init(account: String, disk: StickerDisk) { self.account = account; self.disk = disk }

    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let pending = snapshot.messages.first { $0.delivery == intent.delivery }
        precondition(intent.delivery.phase == .submitting && intent.delivery.recipient == intent.confirmedRecipient)
        precondition(pending?.attachedSticker?.digest == intent.sticker.id)
        precondition(pending?.attachedSticker?.protectedPacket == nil)
        precondition(disk.bytes!.range(of: Data(intent.sticker.original.base64EncodedString().prefix(128).utf8)) == nil)
        if failReceipt { disk.denyWrites = true }
        return .accepted("83")
    }
}

@MainActor
@main
private enum StickerChecks {
    static func main() async throws {
        let demo = DemoStore(source: FixturePacketSource(), disk: StickerDisk())
        demo.refresh()
        let example = MessageKey(threadID: "demo_notes", serverOrLocalID: "1016")
        let sticker = try OutgoingSticker(try demo.demoSticker(for: example))
        precondition(sticker.frames.images.count == 8 && abs(sticker.frames.duration - 0.88) < 0.02)
        let another = try OutgoingSticker.builtin(1)
        precondition(sticker.id != another.id)
        precondition((try? OutgoingSticker(sticker.original.dropLast())) == nil)
        precondition((try? demo.demoSticker(for: .init(threadID: "elsewhere", serverOrLocalID: "1016"))) == nil)

        let stage = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("test-sticker-" + UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: stage) }
        try another.original.write(to: stage)
        let imported = try OutgoingSticker.read(stage)
        precondition(imported.original == another.original)

        let disk = StickerDisk()
        let store = DemoStore(liveAccount: "sticker_fixture", disk: disk)
        let attached = AttachedSticker(digest: sticker.id, protectedPacket: Data([1, 2]))
        let received = ChatMessage(id: "81", threadID: "peer", body: "表情", outgoing: false,
                                   timestamp: 1_700_000_000, attachedSticker: attached)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [received], deferred: [])
        }
        precondition(store.sticker(for: received.key) == attached && store.quoteOriginal(received.key) == nil)
        precondition(DemoStore(liveAccount: "other", disk: disk).sticker(for: received.key) == nil)
        let driver = StickerDriver(account: "sticker_fixture", disk: disk)
        let foreign = StickerDriver(account: "foreign", disk: disk)
        let wrong = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "other", using: driver)
        let notOwner = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: foreign)
        precondition(!wrong && !notOwner && driver.calls == 0 && foreign.calls == 0)
        disk.denyWrites = true
        let blocked = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!blocked && driver.calls == 0)
        disk.denyWrites = false
        let sent = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)
        let canonical = ChatMessage(id: "83", threadID: "peer", body: "表情", outgoing: true,
                                    timestamp: 1_700_000_003, attachedSticker: attached)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [], recalls: [received.key])
        }
        precondition(store.history("peer").filter(\.isLocal).isEmpty)
        precondition(store.sticker(for: received.key) == nil)

        driver.failReceipt = true
        let unknown = await store.sendSticker(another, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!unknown && driver.calls == 2)
        disk.denyWrites = false
        let reopened = DemoStore(liveAccount: "sticker_fixture", disk: disk)
        let unresolved = reopened.history("peer").first { $0.isLocal }!
        precondition(reopened.displayPhase(unresolved) == .needsReview)
        let replay = await reopened.submitText(unresolved.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)
        print("Sticker checks passed: animation intervals, GIF input, account and recipient isolation, outbox and recall.")
    }
}
