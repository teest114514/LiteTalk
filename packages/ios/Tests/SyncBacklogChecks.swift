import Foundation

private final class BacklogInbox: InboxPersistence {
    var bytes: Data?
    var reject = false

    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main
private enum SyncBacklogChecks {
    @MainActor
    static func main() async {
        let disk = BacklogInbox()
        let store = DemoStore(liveAccount: "fixture", disk: disk)
        var fetched: [[UInt8]] = []
        var commits = 0
        func row(_ page: UInt8) -> ChatMessage {
            .init(id: String(2000 + Int(page)), threadID: "peer", body: "fixture \(page)",
                  outgoing: false, timestamp: 1_700_000_000 + Double(page))
        }
        let first = row(1).key
        let second = row(2).key
        await store.refreshLive(authorized: { true }, didCommit: { commits += 1 }) { cursor in
            fetched.append(cursor)
            let next: UInt8 = (cursor.first ?? 0) + 1
            return .init(cursor: [next], hasMore: true, messages: [row(next)], deferred: [],
                         recalls: next == 8 ? [first] : nil)
        }
        precondition(fetched == [[], [1], [2], [3], [4], [5], [6], [7]])
        precondition(store.status == .continuing(8) && store.moreMessagesPending && commits == 1)
        precondition(store.snapshot.cursor == [8] && store.unread(in: "peer") == 8 && store.isRecalled(first))
        let safe = disk.bytes
        let reopened = DemoStore(liveAccount: "fixture", disk: disk)
        precondition(reopened.status == .continuing(0) && reopened.snapshot == store.snapshot)
        precondition(DemoStore(liveAccount: "other", disk: disk).hasOpenLiveInbox == false)

        // A loop back to a cursor in the previous burst cannot overwrite it.
        await reopened.refreshLive(authorized: { true }, didCommit: { commits += 1 }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [5], hasMore: true, messages: [], deferred: [])
        }
        precondition(reopened.status == .failed && reopened.snapshot == store.snapshot && disk.bytes == safe && commits == 1)

        var authorized = true
        await reopened.refreshLive(authorized: { authorized }, didCommit: { commits += 1 }) { cursor in
            precondition(cursor == [8])
            authorized = false
            return .init(cursor: [9], hasMore: false, messages: [row(9)], deferred: [])
        }
        precondition(reopened.snapshot == store.snapshot && disk.bytes == safe && commits == 1)

        disk.reject = true
        await reopened.refreshLive(authorized: { true }, didCommit: { commits += 1 }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [9], hasMore: false, messages: [row(9)], deferred: [], recalls: [second])
        }
        precondition(reopened.status == .failed && reopened.snapshot == store.snapshot && disk.bytes == safe && commits == 1)

        disk.reject = false
        fetched.removeAll()
        await reopened.refreshLive(authorized: { true }, didCommit: { commits += 1 }) { cursor in
            fetched.append(cursor)
            if cursor == [8] {
                return .init(cursor: [9], hasMore: true, messages: [row(8), row(9)], deferred: [], recalls: [second])
            }
            precondition(cursor == [9])
            return .init(cursor: [10], hasMore: false, messages: [row(10)], deferred: [])
        }
        precondition(fetched == [[8], [9]] && commits == 2)
        precondition(reopened.status == .updated(2) && !reopened.moreMessagesPending)
        precondition(reopened.snapshot.cursor == [10] && reopened.snapshot.messages.count == 10)
        precondition(reopened.isRecalled(first) && reopened.isRecalled(second) && reopened.unread(in: "peer") == 10)
        precondition(DemoStore(liveAccount: "fixture", disk: disk).snapshot == reopened.snapshot)
        print("Sync backlog checks passed: eight-page checkpoint, restart, cursor cycles, revocation, write failure, recalls and final drain.")
    }
}
