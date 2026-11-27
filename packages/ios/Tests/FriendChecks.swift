import Foundation

private final class FriendDisk: InboxPersistence {
    var bytes: Data?
    var readOnly = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum FriendChecks {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let draft = FriendDiscovery(query: "alias-1", peer: "peer@stranger",
                                    reference: String(repeating: "a", count: 32), validForSeconds: 600)
        precondition(draft.isValid)
        precondition(FriendDiscovery.targetKey("PEER@stranger") == FriendDiscovery.targetKey("peer"))
        precondition(FriendDiscovery.targetKey("room@chatroom") == nil)
        precondition(!FriendDiscovery.validQuery("a@b") && !FriendDiscovery.validQuery("x y"))
        precondition(FriendDiscovery.validGreeting("你好 👩‍💻") && !FriendDiscovery.validGreeting("a\nb"))
        precondition(FriendPrivacy(chatsOnly: true).wire == ["chats_only":true, "hide_my_posts":false, "hide_their_posts":false])
        precondition(FriendPrivacy().wire == nil)
        precondition(!FriendDiscovery(query: "alias", peer: "peer", reference: "fake", validForSeconds: 600).isValid)

        let disk = FriendDisk()
        let store = try FriendRequestJournal(account: "self", disk: disk)
        disk.readOnly = true
        precondition((try? store.begin(peer: "peer", now: now)) == nil && store.records.isEmpty)
        disk.readOnly = false
        precondition((try? store.begin(peer: "self@stranger", now: now)) == nil)
        let first = try store.begin(peer: draft.peer, now: now)
        precondition(first.outcome == .submitting)
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains(draft.reference!))
        let reopened = try FriendRequestJournal(account: "self", disk: disk)
        precondition(reopened.record(for: "PEER")?.outcome.blocksAnotherRequest == true)
        precondition((try? reopened.begin(peer: "peer", now: now)) == nil)
        precondition((try? FriendRequestJournal(account: "different", disk: disk)) == nil)

        disk.readOnly = true
        precondition((try? reopened.finish(first, outcome: .accepted)) == nil)
        disk.readOnly = false
        try reopened.finish(first, outcome: .needsReview)
        let next = try reopened.begin(peer: "another", now: now)
        try reopened.finish(next, outcome: .rejected)
        let fresh = try reopened.begin(peer: "another@stranger", now: now)
        precondition(fresh.operation != next.operation)
        try reopened.finish(fresh, outcome: .accepted)
        let final = try FriendRequestJournal(account: "self", disk: disk)
        precondition(final.record(for: "another")?.outcome == .accepted)
        precondition(final.record(for: "peer")?.outcome == .needsReview)
        precondition((try? final.begin(peer: "another", now: now)) == nil)
        print("Friend checks passed: strict discovery, local journal, alias isolation, recovery without replay.")
    }
}
