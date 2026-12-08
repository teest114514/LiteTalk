import Foundation

private final class RemovalDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class RemovalDriver: ContactRemovalDriver, TextSubmissionDriver {
    let account: String
    let store: DemoStore
    let disk: RemovalDisk
    var result: ContactRemovalResult = .init(.needsReview)
    var calls = 0

    init(account: String = "fixture_self", store: DemoStore, disk: RemovalDisk) {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult {
        calls += 1
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(saved.contactRemovalAttempts?.contains(attempt) == true && saved.account == account)
        precondition(store.ownsPendingRemoval(attempt) && !store.canMessageIdentity(attempt.peer))
        return result
    }

    func submit(_ submission: TextSubmission) async -> TextSubmissionOutcome {
        preconditionFailure("A pending or removed relationship must not submit a queued send")
    }
}

@MainActor
@main
private enum ContactRemovalChecks {
    static func main() async {
        let disk = RemovalDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = RemovalDriver(store: store, disk: disk)
        let peer = "fixture_peer"
        let other = "another"
        let historyRow = ChatMessage(id: "41", threadID: peer, body: "kept verbatim", outgoing: false, timestamp: 1)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [historyRow], deferred: [])
        }
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 0, more: false, identities: [peer, other])
        }
        precondition(store.rememberContact(.init(id: peer, displayName: "Old label"), requested: peer))
        store.togglePin(peer)
        let queued = store.enqueueText("unsent draft", to: peer)!
        let history = store.history(peer)
        let count = store.unread(in: peer)
        func relation(_ peer: String, _ member: Bool, stamp: Character = "a") -> ContactRemovalSnapshot {
            .init(peer: peer, version: String(repeating: stamp, count: 64), member: member)
        }
        let member = relation(peer, true)
        let absent = relation(peer, false, stamp: "b")
        precondition(store.observeContactRemoval(absent, requested: peer))
        precondition(!store.isContactRemoved(peer)) // no earlier removal claim
        disk.blocked = true
        let blocked = await store.removeContact(from: member, using: driver)
        disk.blocked = false
        let wrong = await store.removeContact(from: member, using: RemovalDriver(account:"other", store:store, disk:disk))
        precondition(blocked.status == .notSubmitted && wrong.status == .notSubmitted && driver.calls == 0)

        driver.result = .init(.awaitingReadback, observed: member)
        let pending = await store.removeContact(from: member, using: driver)
        precondition(pending.status == .awaitingReadback && driver.calls == 1)
        precondition(store.directoryMatches().contains { $0.id == peer } && store.history(peer) == history)
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        let restoredDriver = RemovalDriver(store: reopened, disk: disk)
        let noSend = await reopened.submitText(queued, confirmedRecipient: peer, using: restoredDriver)
        let noRetry = await reopened.removeContact(from: member, using: restoredDriver)
        precondition(!noSend && noRetry.status == .notSubmitted && restoredDriver.calls == 0)
        precondition(!reopened.observeContactRemoval(relation(other, false), requested: peer))
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], contactRemovals: [peer])
        }
        precondition(reopened.snapshot.cursor == [2] && reopened.contactRemovalAttempt(for: peer) == nil)
        precondition(reopened.isContactRemoved(peer) && !reopened.canMessageIdentity(peer))
        precondition(!reopened.directoryMatches().contains { $0.id == peer })
        precondition(reopened.directoryMatches().contains { $0.id == other })
        precondition(reopened.history(peer) == history && reopened.isPinned(peer) && reopened.unread(in: peer) == count)
        precondition(reopened.snapshot.directory?.contacts[peer]?.displayName == "Old label")
        precondition(reopened.enqueueText("no new send", to: peer) == nil)

        await reopened.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 3, rooms: 0, more: false, identities: [peer])
        }
        precondition(!reopened.directoryMatches().contains { $0.id == peer })
        precondition(reopened.observeContactRemoval(member, requested: peer) && reopened.canMessageIdentity(peer))
        precondition(reopened.directoryMatches().contains { $0.id == peer } && reopened.history(peer) == history)

        restoredDriver.result = .init(.confirmed, observed: relation(other, false, stamp: "b"))
        let forged = await reopened.removeContact(from: member, using: restoredDriver)
        precondition(forged.status == .needsReview && !reopened.isContactRemoved(peer))
        precondition(reopened.observeContactRemoval(absent, requested: peer))
        precondition(reopened.isContactRemoved(peer) && reopened.history(peer) == history)
        print("Contact removal checks passed: durable confirmation, no send on pending removal, catalog-only deletion, unchanged chat data.")
    }
}
