import Foundation

private final class RemarkDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class RemarkDriver: ContactRemarkDriver {
    let account: String
    let store: DemoStore
    let disk: RemarkDisk
    var result: ContactRemarkResult = .init(.needsReview)
    var calls = 0

    init(account: String = "fixture_self", store: DemoStore, disk: RemarkDisk) {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult {
        calls += 1
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(saved.remarkAttempts?.contains(claim) == true && saved.account == account)
        precondition(store.ownsPendingRemark(claim) && claim.phase == .submitting)
        return result
    }
}

@MainActor
@main
private enum ContactRemarkChecks {
    static func main() async throws {
        let disk = RemarkDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = RemarkDriver(store: store, disk: disk)
        let peer = "fixture_peer"
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 0, more: false, identities: [peer])
        }
        func snapshot(_ peer: String, draft: String, version: Character) -> ContactRemarkSnapshot {
            .init(remark: draft, version: String(repeating: version, count: 64),
                  profile: .init(id: peer, displayName: draft.isEmpty ? "Nickname" : draft))
        }
        let baseline = snapshot(peer, draft: "Old value", version: "a")
        let fresh = snapshot(peer, draft: "External value", version: "b")
        let verified = snapshot(peer, draft: "", version: "c")
        precondition(store.observeContactRemark(baseline, requested: peer))
        precondition(!store.observeContactRemark(snapshot("foreign", draft: "Foreign", version: "d"), requested: peer))
        precondition(!ContactRemarkSnapshot.validRemark("a\nb") && !ContactRemarkSnapshot.validRemark(" trailing"))
        precondition(ContactRemarkSnapshot.validRemark(""))
        disk.blocked = true
        let blocked = await store.updateContactRemark(from: baseline, desired: "New", using: driver)
        disk.blocked = false
        let wrong = await store.updateContactRemark(from: baseline, desired: "New",
                                                    using: RemarkDriver(account: "other", store: store, disk: disk))
        precondition(blocked.status == .notSubmitted && wrong.status == .notSubmitted && driver.calls == 0)

        driver.result = .init(.stale, observed: fresh)
        let stale = await store.updateContactRemark(from: baseline, desired: "New", using: driver)
        precondition(stale.status == .stale && store.contactRemarkAttempt(for: peer) == nil)
        precondition(store.snapshot.directory?.contacts[peer]?.displayName == "External value")

        driver.result = .init(.awaitingReadback, observed: fresh)
        let awaiting = await store.updateContactRemark(from: fresh, desired: "", using: driver)
        precondition(awaiting.status == .awaitingReadback)
        precondition(store.snapshot.directory?.contacts[peer]?.displayName == "External value")
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        let secondDriver = RemarkDriver(store: reopened, disk: disk)
        let duplicate = await reopened.updateContactRemark(from: fresh, desired: "", using: secondDriver)
        precondition(duplicate.status == .notSubmitted && secondDriver.calls == 0)
        precondition(reopened.observeContactRemark(fresh, requested: peer))
        precondition(reopened.contactRemarkAttempt(for: peer)?.phase == .awaitingReadback)
        precondition(reopened.observeContactRemark(verified, requested: peer))
        precondition(reopened.contactRemarkAttempt(for: peer) == nil)
        precondition(reopened.snapshot.directory?.contacts[peer]?.displayName == "Nickname")

        secondDriver.result = .init(.confirmed, observed: snapshot("elsewhere", draft: "New", version: "d"))
        let foreign = await reopened.updateContactRemark(from: verified, desired: "New", using: secondDriver)
        precondition(foreign.status == .needsReview && reopened.contactRemarkAttempt(for: peer)?.phase == .needsReview)
        precondition(reopened.snapshot.directory?.contacts[peer]?.displayName == "Nickname")
        print("Contact remark checks passed: durable admission, stale-version handling, no optimistic write, and exact readback.")
    }
}
