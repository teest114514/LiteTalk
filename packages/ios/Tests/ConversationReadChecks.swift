import Foundation

private final class ReadDisk: InboxPersistence {
    var data: Data?
    var denyWrites = false
    func load() throws -> Data? { data }
    func save(_ bytes: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        data = bytes
    }
}

@MainActor
private final class ReadDriver: ConversationReadDriver {
    let store: DemoStore
    let disk: ReadDisk
    let account: String
    var attempts: [ConversationReadAttempt] = []
    var result: ConversationReadStatus = .accepted

    init(_ store: DemoStore, _ disk: ReadDisk, account: String = "self_user") {
        self.store = store; self.disk = disk; self.account = account
    }

    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult {
        attempts.append(attempt)
        let durable = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(durable.account == account && durable.readAttempts?[attempt.boundary.thread] == attempt)
        precondition(store.ownsConversationRead(attempt))
        return .init(result, operation: attempt.operation, boundary: attempt.boundary)
    }
}

@MainActor @main
private enum ConversationReadChecks {
    static func main() async {
        let peer = "peer"
        let room = "team@im.chatroom"
        let account = "self_user"
        let disk = ReadDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let driver = ReadDriver(store, disk)
        func row(_ id: String, _ thread: String, _ time: Double, outgoing: Bool = false) -> ChatMessage {
            .init(id: id, threadID: thread, body: id, outgoing: outgoing, timestamp: time)
        }
        func sync(_ store: DemoStore, cursor: UInt8, rows: [ChatMessage], cutoffs: [String: UInt32]? = nil) async {
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [cursor], hasMore: false, messages: rows, deferred: [], readCutoffs: cutoffs)
            }
        }

        // Migrate an old counts-only checkpoint without losing either unread.
        var legacy = InboxSnapshot(account: account)
        legacy.messages = [row("50", peer, 100), row("51", room, 102)]
        legacy.unread = [peer:1, room:1]
        disk.data = try! JSONEncoder().encode(legacy)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let sender = ReadDriver(reopened, disk)
        let first = row("18446744073709551615", peer, 210)
        let sameTime = row("1", peer, 210, outgoing:true)
        let late = row("2", peer, 105)
        await sync(reopened, cursor: 1, rows: [first, sameTime, late], cutoffs: [peer:110, room:101, "nonexistent":300])
        precondition(reopened.unread(in: peer) == 1 && reopened.unread(in: room) == 1)
        precondition(reopened.snapshot.unreadMessageKeys == [first.key, legacy.messages[1].key])
        precondition(reopened.snapshot.readCutoffs?["nonexistent"] == nil)
        let frozen = reopened.conversationReadBoundary(peer)!
        precondition(frozen.serverID == "1" && frozen.throughTime == 210) // arrival order, never ID order
        let newer = row("3", peer, 250)
        await sync(reopened, cursor: 2, rows: [newer, row("4", peer, 100)], cutoffs: [peer:109])
        precondition(reopened.unread(in: peer) == 2) // late arrivals below monotonic cutoff stay read
        let stale = await reopened.syncConversationRead(frozen, confirmedThread: peer, using: sender)
        let current = reopened.conversationReadBoundary(peer)!
        let foreign = await reopened.syncConversationRead(current, confirmedThread: room, using: sender)
        precondition(stale == .notSubmitted && foreign == .notSubmitted && sender.attempts.isEmpty)

        // Reading one visible row cannot clear another offscreen arrival or room.
        precondition(reopened.isUnreadMessage(first.key) && reopened.isUnreadMessage(newer.key))
        disk.denyWrites = true
        precondition(!reopened.markVisibleMessageRead(first.key))
        disk.denyWrites = false
        precondition(reopened.isUnreadMessage(first.key))
        precondition(reopened.markVisibleMessageRead(first.key))
        precondition(!reopened.isUnreadMessage(first.key) && reopened.isUnreadMessage(newer.key))
        precondition(reopened.unread(in: peer) == 1 && reopened.unread(in: room) == 1)
        precondition(!reopened.markVisibleMessageRead(sameTime.key)) // Outgoing is not an unread arrival.

        // Opening the chat only marks local messages; it does not create a receipt.
        reopened.markRead(peer)
        precondition(reopened.unread(in: peer) == 0 && reopened.lastConversationRead(peer) == nil)
        precondition(reopened.unread(in: room) == 1 && reopened.lastConversationRead(room) == nil)
        disk.denyWrites = true
        let blocked = await reopened.syncConversationRead(current, confirmedThread: peer, using: sender)
        disk.denyWrites = false
        precondition(blocked == .notSubmitted && sender.attempts.isEmpty)
        sender.result = .needsReview
        let uncertain = await reopened.syncConversationRead(current, confirmedThread: peer, using: sender)
        precondition(uncertain == .needsReview && sender.attempts.count == 1)
        let afterRestart = DemoStore(liveAccount: account, disk: disk)
        let next = ReadDriver(afterRestart, disk)
        let replay = await afterRestart.syncConversationRead(current, confirmedThread: peer, using: next)
        precondition(replay == .needsReview && next.attempts.isEmpty)

        await sync(afterRestart, cursor: 3, rows: [row("5", peer, 260)], cutoffs: [peer:250])
        precondition(afterRestart.unread(in: peer) == 1)
        let fresh = afterRestart.conversationReadBoundary(peer)!
        next.result = .notSubmitted
        let unsent = await afterRestart.syncConversationRead(fresh, confirmedThread: peer, using: next)
        next.result = .accepted
        let accepted = await afterRestart.syncConversationRead(fresh, confirmedThread: peer, using: next)
        precondition(unsent == .notSubmitted && accepted == .accepted && next.attempts.count == 2)
        precondition(next.attempts[0].operation == next.attempts[1].operation)
        precondition(afterRestart.unread(in: room) == 1 && afterRestart.unread(in: peer) == 0)

        let beforeFailure = afterRestart.snapshot
        disk.denyWrites = true
        await sync(afterRestart, cursor: 4, rows: [], cutoffs: [room:1000])
        disk.denyWrites = false
        precondition(afterRestart.snapshot == beforeFailure)
        await sync(afterRestart, cursor: 4, rows: [], cutoffs: [room:102])
        precondition(afterRestart.unread(in: room) == 0 && afterRestart.history(room).count == 1)
        precondition(driver.attempts.isEmpty)
        _ = store
        print("Conversation read checks passed: durable exact cutoffs, scoped reads, lossless boundaries, no ambiguous replay, and local-only opening.")
    }
}
