import Foundation

private final class ActivityDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum SyncActivityChecks {
    static func main() async throws {
        let account = "activity_fixture"
        let disk = ActivityDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let row = ChatMessage(id: "810", threadID: "synthetic_peer", body: "fixture text", outgoing: false,
                              timestamp: 1_700_000_000)
        let other = ChatMessage(id: row.id, threadID: "other_peer", body: "other fixture text", outgoing: false,
                                timestamp: row.timestamp)
        precondition(store.snapshot.syncJournal == nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [row, other], deferred: [])
        }
        let journal = store.snapshot.syncJournal!
        precondition(journal.events.map(\.message) == [row.key, other.key])
        precondition(journal.events.allSatisfy { $0.kind == .messageCommitted })
        let encodedJournal = try JSONEncoder().encode(journal)
        precondition(!String(decoding: encodedJournal, as: UTF8.self).contains(row.body))
        precondition(store.taskDestinations([(row.key, other.key)])[row.key]?.1 == row.key)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [row, other], deferred: [])
        }
        precondition(store.snapshot.syncJournal == journal)
        let beforeFailure = disk.bytes
        await store.refreshLive(authorized: { true }) { cursor in
            if cursor == [2] {
                return .init(cursor: [3], hasMore: true, messages: [], deferred: [], recalls: [row.key])
            }
            throw CocoaError(.fileReadUnknown)
        }
        precondition(disk.bytes == beforeFailure && store.snapshot.syncJournal == journal && !store.isRecalled(row.key))
        disk.rejectWrites = true
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [row.key])
        }
        precondition(store.snapshot.cursor == [2] && store.snapshot.syncJournal == journal && !store.isRecalled(row.key))
        disk.rejectWrites = false
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [row.key])
        }
        precondition(store.snapshot.syncJournal?.events.last?.kind == .messageRecalled)
        precondition(store.taskDestinations([(row.key, nil), (other.key, nil)])[row.key] == nil)
        let peer = "fixture_contact"
        let lookup = ContactChangePage(cursor: Data([1]), more: false,
                                       events: [.init(kind: .lookup, peer: peer)], deferred: [])
        precondition(store.applyContactChanges(lookup, since: store.snapshot))
        precondition(store.snapshot.syncJournal?.events.count == 3)
        let observed = ContactChangeObservation(profile: .init(id: peer, displayName: "Synthetic"),
                                                member: true, preferences: nil)
        precondition(store.applyContactChangeObservation(observed, peer: peer, since: store.snapshot))
        precondition(store.snapshot.syncJournal?.events.last?.kind == .contactUpdated)
        let removal = ContactChangePage(cursor: Data([2]), more: false,
                                        events: [.init(kind: .remove, peer: peer)], deferred: [])
        precondition(store.applyContactChanges(removal, since: store.snapshot))
        precondition(store.snapshot.syncJournal?.events.last?.kind == .contactRemoved)
        precondition(store.applyContactChanges(removal, since: store.snapshot))
        precondition(store.snapshot.syncJournal?.events.count == 5)

        let page = store.snapshot.syncJournal!.replay()
        let unread = store.unreadCount
        let through = page.events.last!.id
        disk.rejectWrites = true
        precondition(!store.acknowledgeSyncEvents(from: page.from, through: through))
        precondition(store.snapshot.syncJournal?.bookmark == 0)
        disk.rejectWrites = false
        precondition(store.acknowledgeSyncEvents(from: page.from, through: through))
        precondition(!store.acknowledgeSyncEvents(from: page.from, through: through))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.snapshot.syncJournal?.bookmark == through && reopened.unreadCount == unread)
        let foreign = DemoStore(liveAccount: "other_activity_account", disk: disk)
        precondition(foreign.snapshot.syncJournal == nil && !foreign.acknowledgeSyncEvents(from: page.from, through: through))

        var bounded = LocalSyncJournal()
        let changes = Array(repeating: LocalSyncEvent.Change(kind: .groupUpdated), count: LocalSyncJournal.capacity)
        bounded.append(changes)
        let beforePrune = bounded.replay()
        bounded.append(Array(changes.prefix(3)))
        let afterPrune = bounded.replay()
        precondition(bounded.isValid && bounded.events.count == LocalSyncJournal.capacity)
        precondition(afterPrune.discarded == 3 && afterPrune.events.first?.id == 4)
        precondition(!bounded.acknowledge(from: beforePrune.from, through: beforePrune.events.last!.id))
        precondition(!bounded.acknowledge(from: page.from, through: through))
        precondition(!bounded.acknowledge(from: afterPrune.from, through: bounded.events.last!.id))
        precondition(bounded.acknowledge(from: afterPrune.from, through: afterPrune.events.last!.id))
        precondition(bounded.replay().discarded == 0 && bounded.replay().events.first?.id == afterPrune.events.last!.id + 1)
        print("Sync activity checks passed: atomic sync, replay deduplication, recall, directory confirmation, restart, account isolation, and retention gaps.")
    }
}
