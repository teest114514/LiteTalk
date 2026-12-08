import Foundation

private final class PrivacyDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class PrivacyDriver: ContactPrivacyDriver, ContactRemarkDriver {
    let account: String
    let store: DemoStore
    let disk: PrivacyDisk
    var result: ContactPrivacyResult = .init(.needsReview)
    var calls = 0

    init(account: String = "fixture_self", store: DemoStore, disk: PrivacyDisk) {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitContactPrivacy(_ claim: ContactPrivacyAttempt) async -> ContactPrivacyResult {
        calls += 1
        let current = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(current.privacyAttempts?.contains(claim) == true && current.account == account)
        precondition(store.ownsPendingPrivacy(claim))
        return result
    }

    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult {
        preconditionFailure("An unresolved privacy change must block remark submission")
    }
}

@MainActor
@main
private enum ContactPrivacyChecks {
    static func main() async {
        let disk = PrivacyDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = PrivacyDriver(store: store, disk: disk)
        let peer = "fixture_peer"
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 0, more: false, identities: [peer])
        }
        func view(_ settings: FriendPrivacy, _ stamp: Character, peer: String = "fixture_peer") -> ContactPrivacySnapshot {
            .init(peer: peer, version: String(repeating: stamp, count: 64), settings: settings)
        }
        let before = view(.init(), "a")
        let partial = view(.init(chatsOnly: true), "b")
        let complete = view(.init(chatsOnly: true, hideMyPosts: true), "c")
        precondition(FriendPrivacy().selectionWire == ["chatsOnly":false, "hideMyPosts":false, "hideTheirPosts":false])
        disk.blocked = true
        let noCommit = await store.updateContactPrivacy(from: before, desired: complete.settings, using: driver)
        disk.blocked = false
        let wrong = await store.updateContactPrivacy(from: before, desired: complete.settings,
            using: PrivacyDriver(account: "foreign", store: store, disk: disk))
        precondition(noCommit.status == .notSubmitted && wrong.status == .notSubmitted && driver.calls == 0)

        driver.result = .init(.partialPending, observed: before, partialTarget: partial.settings)
        let pending = await store.updateContactPrivacy(from: before, desired: complete.settings, using: driver)
        precondition(pending.status == .partialPending && driver.calls == 1)
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        let restoredDriver = PrivacyDriver(store: reopened, disk: disk)
        precondition(reopened.contactPrivacyAttempt(for: peer)?.partialTarget == partial.settings)
        precondition(reopened.observeContactPrivacy(before, requested: peer))
        precondition(reopened.contactPrivacyAttempt(for: peer)?.phase == .partialPending)
        let duplicate = await reopened.updateContactPrivacy(from: before, desired: complete.settings, using: restoredDriver)
        precondition(duplicate.status == .notSubmitted && restoredDriver.calls == 0)
        let noRemark = await reopened.updateContactRemark(
            from: .init(remark: "", version: before.version, profile: .init(id: peer, displayName: "Peer")),
            desired: "New", using: restoredDriver)
        precondition(noRemark.status == .notSubmitted)
        precondition(!reopened.observeContactPrivacy(view(partial.settings, "c", peer: "other"), requested: peer))
        precondition(reopened.observeContactPrivacy(partial, requested: peer))
        precondition(reopened.contactPrivacyAttempt(for: peer) == nil)

        restoredDriver.result = .init(.confirmed, observed: complete)
        let confirmed = await reopened.updateContactPrivacy(from: partial, desired: complete.settings, using: restoredDriver)
        precondition(confirmed.status == .confirmed && restoredDriver.calls == 1)
        restoredDriver.result = .init(.confirmed, observed: complete)
        let unverified = await reopened.updateContactPrivacy(from: complete, desired: before.settings, using: restoredDriver)
        precondition(unverified.status == .needsReview && reopened.contactPrivacyAttempt(for: peer)?.phase == .needsReview)
        precondition(reopened.observeContactPrivacy(complete, requested: peer))
        precondition(reopened.contactPrivacyAttempt(for: peer)?.phase == .needsReview)
        print("Contact privacy checks passed: partial readback, exact identity, same-peer edit fencing and no restart replay.")
    }
}
