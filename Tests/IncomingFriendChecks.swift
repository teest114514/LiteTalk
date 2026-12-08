import Foundation

private final class RequestDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class RequestDriver: FriendAcceptanceDriver {
    let account: String
    let store: DemoStore
    let disk: RequestDisk
    var outcome: FriendRequestOutcome = .accepted
    var calls = 0

    init(account: String = "fixture_self", store: DemoStore, disk: RequestDisk) {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                privacy: FriendPrivacy) async -> FriendRequestOutcome {
        calls += 1
        let durable = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(durable.account == account && durable.friendAcceptances?.contains(record) == true)
        precondition(record.outcome == .submitting && record.matches(request))
        precondition(privacy.chatsOnly)
        precondition(store.ownsPendingAcceptance(record, request: request))
        let target = store.friendHistoryDeletion(for: request.peer)!
        precondition(store.deleteFriendHistory(target) == .accepting)
        return outcome
    }
}

@MainActor
@main
private enum IncomingFriendChecks {
    static func main() async throws {
        let disk = RequestDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let now = Date()
        let ts = UInt32(now.timeIntervalSince1970)
        func event(_ peer: String, id: String, time: UInt32, fromPeer: Bool = true,
                   greeting: String = "hello") -> IncomingFriendEvent {
            let raw = Data((peer + id).utf8)
            return .init(peer: peer, serverID: id, timestamp: time, greeting: greeting, incoming: fromPeer,
                         eligible: fromPeer, sourceHash: ForwardedRecord.hash(raw), protectedPacket: fromPeer ? raw : nil)
        }
        let old = event("one", id: "8", time: ts - 170, greeting: "早上好")
        let expired = event("expired", id: "8", time: ts - 259_201)
        let current = event("one@stranger", id: "10", time: ts - 60)
        let response = event("one", id: "11", time: ts - 30, fromPeer: false, greeting: "你好")
        let sentOnly = event("outbound", id: "19", time: ts - 70, fromPeer: false)
        let second = event("two", id: "10", time: ts - 160)
        let third = event("three", id: "8", time: ts - 145)
        let tied = [event("tie", id: "20", time: ts - 120), event("tie", id: "21", time: ts - 120)]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [], deferred: [],
                  friendRequests: [old, expired, current, response, sentOnly, second, third] + tied)
        }
        precondition(store.snapshot.cursor == [1] && store.history("one").isEmpty && store.chats.isEmpty)
        precondition(store.incomingFriends.count == 5)
        precondition(store.friendRequestRows(.all).count == 6)
        precondition(store.friendRequestRows(.all).first == response)
        precondition(store.friendRequestRows(.outgoing) == [response, sentOnly])
        precondition(store.friendRequestRows(.incoming, query: "ONE 早上好").map(\.serverID) == ["8"])
        precondition(store.friendRequestRows(.outgoing, query: "早上好").isEmpty)
        precondition(store.friendRequestRows(.all, query: String(repeating: "a", count: 513)).isEmpty)
        precondition(store.friendHistory(for: "ONE@stranger", direction: .all).map(\.serverID) == ["11", "10", "8"])
        precondition(store.friendHistory(for: "outbound").isEmpty && !store.canAcceptFriend(sentOnly))
        precondition(DemoStore(liveAccount: "other", disk: disk).friendRequestRows(.all).isEmpty)
        precondition(store.friendHistory(for: "one").map(\.serverID) == ["10", "8"])
        precondition(store.friendHistory(for: "one").allSatisfy { $0.protectedPacket == nil })
        precondition(store.friendHistory(for: "expired").first?.protectedPacket == nil)
        precondition(store.friendHistory(for: "tie").allSatisfy { $0.protectedPacket == nil })
        precondition(store.canAcceptFriend(second) && store.canAcceptFriend(third))
        precondition(!store.canAcceptFriend(current))

        let driver = RequestDriver(store: store, disk: disk)
        let privacy = FriendPrivacy(chatsOnly: true)
        let wrong = await store.acceptFriend(second, privacy: privacy, using: RequestDriver(account:"other", store:store, disk:disk))
        let stale = await store.acceptFriend(current, privacy: privacy, using: driver)
        disk.blocked = true
        let noWrite = await store.acceptFriend(second, privacy: privacy, using: driver)
        disk.blocked = false
        precondition(wrong == .notSubmitted && stale == .notSubmitted && noWrite == .notSubmitted && driver.calls == 0)
        let accepted = await store.acceptFriend(second, privacy: privacy, using: driver)
        precondition(accepted == .accepted && driver.calls == 1)
        precondition(store.friendHistory(for: second.peer).first?.protectedPacket == nil)
        precondition(!store.canAcceptFriend(second))
        driver.outcome = .needsReview
        let unclear = await store.acceptFriend(third, privacy: privacy, using: driver)
        precondition(unclear == .needsReview && driver.calls == 2)
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(reopened.friendAcceptance(for: "two")?.outcome == .accepted)
        let denied = await reopened.acceptFriend(third, privacy: privacy, using: driver)
        precondition(denied == .notSubmitted && driver.calls == 2)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], friendRequests: [second, third])
        }
        precondition(reopened.snapshot.cursor == [2])
        precondition(reopened.friendHistory(for: "two").first?.protectedPacket == nil)
        precondition(reopened.friendHistory(for: "three").first?.protectedPacket == nil)

        let before = reopened.friendHistoryDeletion(for: "ONE@stranger")!
        precondition(before.count == 3)
        let additional = event("one", id: "12", time: ts - 15, fromPeer: false)
        let chat = ChatMessage(id: "42", threadID: "one", body: "chat stays intact", outgoing: false, timestamp: Double(ts))
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [chat], deferred: [], friendRequests: [additional])
        }
        precondition(reopened.deleteFriendHistory(before) == .changed)
        let reviewed = reopened.friendHistoryDeletion(for: "one")!
        precondition(reviewed.count == 4)
        let wrongAccount = FriendHistoryDeletion(account: "other", peerKey: reviewed.peerKey, versions: reviewed.versions)
        precondition(reopened.deleteFriendHistory(wrongAccount) == .changed)
        disk.blocked = true
        let priorDisk = disk.bytes
        precondition(reopened.deleteFriendHistory(reviewed) == .storageUnavailable)
        disk.blocked = false
        precondition(disk.bytes == priorDisk && reopened.friendHistoryDeletion(for: "one") == reviewed)
        let unrelated = reopened.friendHistory(for: "outbound", direction: .all)
        precondition(reopened.deleteFriendHistory(reviewed) == .deleted)
        precondition(reopened.friendHistory(for: "one", direction: .all).isEmpty &&
                     reopened.inboxSearch("早上好", scope: .others, messageCategories: [], messageLimit: 1).requests.isEmpty)
        precondition(reopened.friendHistory(for: "outbound", direction: .all) == unrelated)
        precondition(reopened.history("one").map(\.body) == [chat.body])
        let keptReceipt = reopened.friendAcceptance(for: second.peer)
        let secondReview = reopened.friendHistoryDeletion(for: second.peer)!
        precondition(reopened.deleteFriendHistory(secondReview) == .deleted)
        precondition(reopened.friendAcceptance(for: second.peer) == keptReceipt)
        precondition(!reopened.canAcceptFriend(second) && driver.calls == 2)

        let restored = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(restored.friendHistoryDeletion(for: "one") == nil)
        precondition(restored.snapshot.deletedFriendRequestIdentities?.count == 5)
        precondition(restored.friendAcceptance(for: "two") == keptReceipt && restored.snapshot.cursor == [3])
        precondition(disk.bytes?.range(of: Data(old.greeting.utf8)) == nil)
        let new = event("one", id: "13", time: ts)
        await restored.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [],
                  friendRequests: [old, current, response, additional, second, event("ONE", id: "10", time: current.timestamp), new])
        }
        precondition(restored.snapshot.cursor == [4] && restored.friendHistory(for: "one", direction: .all) == [new])
        precondition(restored.canAcceptFriend(new) && !restored.canAcceptFriend(current))
        precondition(restored.friendHistoryDeletion(for: second.peer) == nil && restored.friendAcceptance(for: "two") == keptReceipt)
        print("IncomingFriendChecks: accept fences, exact local deletion, atomic writes, restart and replay suppression passed")
    }
}
