import Foundation

private final class GroupDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor private final class GroupDriver: GroupCreationDriver {
    let account: String
    let store: DemoStore
    let disk: GroupDisk
    var reply: (GroupCreationAttempt) -> GroupCreationResult = { .init(.notSubmitted, operation: $0.operation) }
    var calls = 0

    init(store: DemoStore, disk: GroupDisk, account: String = "fixture_self") {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult {
        calls += 1
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(saved.account == account && saved.pendingGroupCreations?.contains(attempt) == true)
        precondition(store.ownsPendingGroupCreation(attempt))
        return reply(attempt)
    }
}

@MainActor @main private enum GroupCreationChecks {
    static func main() async {
        let disk = GroupDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = GroupDriver(store: store, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false,
                  identities: ["alice", "bob", "charlie", "doris", "fixture_self", "prior@chatroom"])
        }
        let design = GroupCreationDraft(members: ["bob", "alice"], name: "  读书群  ")
        precondition(design.members == ["alice", "bob"] && design.name == "读书群")
        precondition(Set(store.groupCreationCandidates().map(\.id)) == ["alice", "bob", "charlie", "doris"])
        // This contact is known only through chat history. Neither UI nor a direct
        // submission may use that history as address-book membership.
        let historyDisk = GroupDisk()
        var historySnapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        historySnapshot.messages.append(.init(id: "42", threadID: "history_only", body: "hello",
                                             outgoing: false, timestamp: 100))
        historyDisk.bytes = try! JSONEncoder().encode(historySnapshot)
        let historyStore = DemoStore(liveAccount: driver.account, disk: historyDisk)
        let historyDriver = GroupDriver(store: historyStore, disk: historyDisk)
        precondition(historyStore.isKnownIdentity("history_only"))
        precondition(historyStore.contactCardCandidates("").first?.id == driver.account)
        precondition(historyStore.contactCardCandidates("alice").map(\.id) == ["alice"])
        precondition(historyStore.contactCardCandidates("我的名片").map(\.id) == [driver.account])
        for denied in ["self", "filehelper", "history_only", "prior@chatroom", "visitor@stranger"] {
            precondition(!historyStore.permitsContactCard(denied))
        }
        precondition(!historyStore.groupCreationCandidates().contains { $0.id == "history_only" })
        let denied = await historyStore.createGroup(.init(members: ["alice", "history_only"], name: ""),
                                                   using: historyDriver)
        precondition(denied.status == .notSubmitted && historyDriver.calls == 0)
        for invalid in [
            GroupCreationDraft(members: ["alice", "ALICE"], name: ""),
            .init(members: ["alice", "missing"], name: ""),
            .init(members: ["alice", "prior@chatroom"], name: ""),
            .init(members: ["alice", "bob"], name: "a\u{202E}b")
        ] {
            let result = await store.createGroup(invalid, using: driver)
            precondition(result.status == .notSubmitted)
        }
        let crossAccount = await store.createGroup(design, using: GroupDriver(store: store, disk: disk, account: "other"))
        disk.blocked = true
        let noCommit = await store.createGroup(design, using: driver)
        disk.blocked = false
        precondition(crossAccount.status == .notSubmitted && noCommit.status == .notSubmitted && driver.calls == 0)
        let notSubmitted = await store.createGroup(design, using: driver)
        precondition(notSubmitted.status == .notSubmitted && !store.isGroupCreationHeld(design))

        driver.reply = { .init(.created, operation: $0.operation, roomID: "noncanonical@chatroom@chatroom", reportedMembers: 2) }
        let uncertain = await store.createGroup(design, using: driver)
        precondition(uncertain.status == .needsReview && store.chats.isEmpty)
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        let next = GroupDriver(store: reopened, disk: disk)
        let renamed = GroupCreationDraft(members: ["alice", "bob"], name: "另一个名字")
        let noReplay = await reopened.createGroup(renamed, using: next)
        precondition(noReplay.status == .notSubmitted && next.calls == 0)
        precondition(reopened.unresolvedGroupCreations.count == 1 && !reopened.isKnownIdentity("noncanonical@chatroom@chatroom"))

        let other = GroupCreationDraft(members: ["alice", "charlie"], name: "")
        next.reply = { .init(.created, operation: $0.operation, roomID: "created@chatroom",
                              name: "已确认的名字", reportedMembers: 0) }
        let accepted = await reopened.createGroup(other, using: next)
        precondition(accepted.status == .created && next.calls == 1 && !reopened.isGroupCreationHeld(other))
        precondition(reopened.chats.first?.title == "已确认的名字" && reopened.history("created@chatroom").isEmpty)
        precondition(reopened.isKnownIdentity("created@chatroom") && reopened.canMessageIdentity("created@chatroom"))

        let finalDraft = GroupCreationDraft(members: ["doris", "charlie"], name: "")
        next.reply = { attempt in
            disk.blocked = true // server replied, local acknowledgement was not saved
            return .init(.created, operation: attempt.operation, roomID: "unsaved@chatroom", reportedMembers: 2)
        }
        let notWritten = await reopened.createGroup(finalDraft, using: next)
        disk.blocked = false
        let finalStore = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(notWritten.status == .needsReview && finalStore.isGroupCreationHeld(finalDraft))
        precondition(finalStore.chats.map(\.id) == ["created@chatroom"] && finalStore.history("created@chatroom").isEmpty)
        precondition(finalStore.unresolvedGroupCreations.count == 2)
        print("Group creation checks passed: exact confirmed members, durable admission, no replay, and no fabricated messages.")
    }
}
