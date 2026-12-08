import Foundation

private final class ProjectionDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main @MainActor
private enum LocalProjectionRepairChecks {
    static func main() async {
        let account = "fixture_self"
        let peer = "fixture_peer"
        let disk = ProjectionDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let original = ChatMessage(id: "17", threadID: peer, body: "Only before recall", outgoing: false, timestamp: 100)
        let new = fixture(from: peer, to: account, id: 18, type: 1, text: "Recovered fixture")
        let revoke = fixture(from: account, to: peer, id: 19, type: 10002,
            text: "<sysmsg type='revokemsg'><revokemsg><session>\(peer)</session><newmsgid>17</newmsgid></revokemsg></sysmsg>")
        let unsupported = fixture(from: peer, to: account, id: 20, type: 12345, text: "Unsupported")
        let unknown = DeferredCommand(kind: 4096, payload: [1, 2, 3])
        let historicContact = DeferredCommand(kind: 4, payload: [4, 5, 6])
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [11], hasMore: false, messages: [original],
                  deferred: [new, unknown, revoke, historicContact, unsupported])
        }
        let review = store.reviewLocalProjection()!
        precondition(review.count == 3 && store.pendingProjectionCount == 5 && store.unread(in: peer) == 1)
        let initial = disk.bytes
        let declined = await store.repairLocalProjection(review, permitted: { false })
        precondition(declined == .changed && disk.bytes == initial)
        let forgedAccount = LocalProjectionReview(account: "other", cursor: review.cursor, commands: review.commands)
        let wrong = await store.repairLocalProjection(forgedAccount, permitted: { true })
        precondition(wrong == .changed && disk.bytes == initial)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [12], hasMore: false, messages: [], deferred: [])
        }
        let stale = await store.repairLocalProjection(review, permitted: { true })
        precondition(stale == .changed)
        let current = store.reviewLocalProjection()!
        let beforeWrite = disk.bytes
        disk.blocked = true
        let couldNotSave = await store.repairLocalProjection(current, permitted: { true })
        precondition(couldNotSave == .storageUnavailable && disk.bytes == beforeWrite && store.snapshot.cursor == [12])
        precondition(store.history(peer).allSatisfy { $0.body != original.body } && store.isRecalled(original.key))
        precondition(store.pendingProjectionCount == 5)
        disk.blocked = false
        let repaired = await store.repairLocalProjection(current, permitted: { true })
        precondition(repaired == .applied(processed: 2, addedMessages: 1, remaining: 3))
        precondition(store.snapshot.cursor == [12] && store.unread(in: peer) == 1)
        precondition(store.snapshot.unreadMessageKeys == [original.key]) // No new unread from repair; recall isn't a read receipt.
        precondition(store.snapshot.deferred == [unknown, historicContact, unsupported])
        precondition(store.history(peer).contains { $0.id == "18" && $0.body == "Recovered fixture" })
        precondition(store.snapshot.syncJournal?.events.contains {
            $0.kind == .messageCommitted && $0.message?.serverOrLocalID == "18"
        } == true)
        let after = disk.bytes
        let remaining = store.reviewLocalProjection()!
        let unchanged = await store.repairLocalProjection(remaining, permitted: { true })
        precondition(unchanged == .unchanged(remaining: 3) && disk.bytes == after)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.snapshot.deferred == [unknown, historicContact, unsupported] && reopened.snapshot.cursor == [12])
        precondition(reopened.isRecalled(original.key) && reopened.unread(in: peer) == 1)

        let invalid = DeferredCommand(kind: 5, payload: [0x0a, 0xff])
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [13], hasMore: false, messages: [], deferred: [invalid])
        }
        let invalidBefore = disk.bytes
        let failed = await reopened.repairLocalProjection(reopened.reviewLocalProjection()!, permitted: { true })
        precondition(failed == .invalidProjection && disk.bytes == invalidBefore && reopened.snapshot.cursor == [13])
        await archivedCommandsCanBeRepaired(account: account, peer: peer)
        await applicationMessagesUpgradeWithoutDuplicating(account: account, peer: peer)
        await sharedStickerGetsSourceOnReopen(account: account, peer: peer)
        print("Local projection repair checks passed: no cursor advance, atomic writes, recall masking, and untouched unsupported commands.")
    }

    private static func archivedCommandsCanBeRepaired(account: String, peer: String) async {
        let disk = ProjectionDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let unsupported = (1...256).map { fixture(from: peer, to: account, id: UInt64($0), type: 12345, text: "Unknown") }
        let archived = fixture(from: peer, to: account, id: 257, type: 1, text: "Archived fixture")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [9], hasMore: false, messages: [], deferred: unsupported + [archived])
        }
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.reviewLocalProjection()?.count == 257)
        let outcome = await reopened.repairLocalProjection(reopened.reviewLocalProjection()!, permitted: { true })
        precondition(outcome == .applied(processed: 1, addedMessages: 1, remaining: 256))
        precondition(reopened.snapshot.cursor == [9] && reopened.snapshot.deferred == unsupported &&
                     reopened.snapshot.deferredOverflow == nil && reopened.history(peer).first?.id == "257")

        // A byte limit, not simply the number of entries, may require spill.
        let full = DeferredCommand(kind: 4_001, payload: Array(repeating: 3, count: 512 * 1024))
        let extra = DeferredCommand(kind: 4_002, payload: [7])
        var checkpoint = InboxSnapshot(account: account)
        try! checkpoint.retainDeferred([full, extra])
        precondition(checkpoint.deferred == [full] && checkpoint.deferredOverflow?.map(\.unpacked) == [extra])
    }

    private static func applicationMessagesUpgradeWithoutDuplicating(account: String, peer: String) async {
        let store = DemoStore(liveAccount: account, disk: ProjectionDisk())
        let summary = fixture(from: peer, to: account, id: 700, type: 49,
            text: "<msg><appmsg><type>87</type><textannouncement>Hello &amp; welcome</textannouncement></appmsg></msg>")
        let unknown = fixture(from: peer, to: account, id: 701, type: 49,
            text: "<msg><appmsg><type>999</type><title>private-nested-title</title></appmsg></msg>")
        let stub = ChatMessage(id: "700", threadID: peer, body: ApplicationMessageProjection.unsupportedBody,
                               outgoing: false, timestamp: 100,
                               applicationMessage: .init(subtype: 87, placeholder: true))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [42], hasMore: false, messages: [stub], deferred: [summary, unknown])
        }
        precondition(store.quoteOriginal(stub.key) == nil && store.copyableChatText(stub) == nil)
        precondition(!LocalConversationReader.replyable(stub))
        let repaired = await store.repairLocalProjection(store.reviewLocalProjection()!, permitted: { true })
        precondition(repaired == .applied(processed: 1, addedMessages: 1, remaining: 1))
        let rows = store.history(peer)
        precondition(rows.count == 2 && store.unread(in: peer) == 1 && store.snapshot.cursor == [42])
        let notice = rows.first { $0.id == "700" }!
        precondition(notice.applicationMessage?.subtype == 87 && store.quoteOriginal(notice.key) == nil)
        precondition(notice.body == "群公告\nHello & welcome")
        let fallback = rows.first { $0.id == "701" }!
        precondition(fallback.isUnsupportedApplicationMessage && fallback.body == ApplicationMessageProjection.unsupportedBody)
        precondition(store.snapshot.deferred == [unknown])
        let repeated = await store.repairLocalProjection(store.reviewLocalProjection()!, permitted: { true })
        precondition(repeated == .unchanged(remaining: 1) && store.history(peer).count == 2)
    }

    private static func sharedStickerGetsSourceOnReopen(account: String, peer: String) async {
        let disk = ProjectionDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let digest = "0123456789abcdef0123456789abcdef"
        let packet = fixture(from: peer, to: account, id: 734, type: 49,
            text: "<msg><appmsg><type>8</type></appmsg><emoji len='64' md5='\(digest)' externurl='https://wxapp.tc.qq.com/fixture'/></msg>")
        let old = ChatMessage(id: "734", threadID: peer, body: "表情", outgoing: false, timestamp: 100,
                              attachedSticker: .init(digest: nil, protectedPacket: nil))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [77], hasMore: false, messages: [old], deferred: [packet])
        }
        let restored = DemoStore(liveAccount: account, disk: disk)
        let available = restored.sticker(for: old.key)
        precondition(available?.digest == digest && available?.protectedPacket == Data(packet.payload))
        precondition(restored.snapshot.cursor == [77] && restored.snapshot.deferred.isEmpty &&
                     restored.history(peer).count == 1 && restored.unread(in: peer) == 1)
    }

    private static func fixture(from: String, to: String, id: UInt64, type: UInt64, text: String) -> DeferredCommand {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value, result: [UInt8] = []
            while value >= 128 { result.append(UInt8(value & 127) | 128); value >>= 7 }
            return result + [UInt8(value)]
        }
        func number(_ field: UInt64, _ value: UInt64) -> [UInt8] { varint(field << 3) + varint(value) }
        func bytes(_ field: UInt64, _ value: [UInt8]) -> [UInt8] {
            varint((field << 3) | 2) + varint(UInt64(value.count)) + value
        }
        let fields = [
            number(1, 1), bytes(2, bytes(1, Array(from.utf8))), bytes(3, bytes(1, Array(to.utf8))),
            number(4, type), bytes(5, bytes(1, Array(text.utf8))), number(6, 0), number(7, 0),
            bytes(8, number(1, 0) + bytes(2, [])), number(9, 100), number(12, id)
        ]
        return .init(kind: 5, payload: fields.flatMap { $0 })
    }
}
