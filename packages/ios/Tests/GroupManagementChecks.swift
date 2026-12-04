import Foundation

private final class GroupManagementDisk: InboxPersistence {
    var data: Data?
    var denyWrites = false
    func load() throws -> Data? { data }
    func save(_ bytes: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        data = bytes
    }
}

@MainActor
private final class ManagementDriver: GroupEditDriver {
    let account: String
    let store: DemoStore
    let disk: GroupManagementDisk
    var calls = 0
    var response: (GroupEditAttempt) -> GroupEditResult = { .init(.notSubmitted, operation: $0.operation) }

    init(store: DemoStore, disk: GroupManagementDisk, account: String = "owner") {
        self.store = store
        self.disk = disk
        self.account = account
    }

    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult {
        calls += 1
        precondition(store.ownsPendingGroupEdit(attempt))
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(saved.account == account && saved.groupEditAttempts == [attempt])
        return response(attempt)
    }
}

@MainActor @main
private enum GroupManagementChecks {
    static func main() async throws {
        let room = "group@chatroom"
        let peer = GroupMember(id: "peer", displayName: "朋友")
        let extra = GroupMember(id: "extra", displayName: "另一个朋友")
        let owner = GroupMember(id: "owner", displayName: "我", role: .owner)
        let admin = GroupMember(id: "admin", displayName: "管理员", role: .admin)
        let disk = GroupManagementDisk()
        let store = DemoStore(liveAccount: "owner", disk: disk)
        let driver = ManagementDriver(store: store, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: [room, peer.id, extra.id])
        }
        func view(_ name: String, _ members: [GroupMember], id: String = room, version: UInt32 = 1,
                  stamp: Character = "a", complete: Bool = true, canRemove: Bool = true) -> GroupManagementSnapshot {
            .init(room: id, version: String(repeating: stamp, count: 64), title: name,
                  roster: .init(room: id, version: version, complete: complete, members: members), canRemove: canRemove)
        }
        let base = view("旧名称", [owner, admin, peer, extra], version: 2)
        let rename = GroupChange(.rename, room: room, name: "  新群名称  ")
        let remove = GroupChange(.remove, room: room, members: [extra.id, peer.id])
        precondition(rename.wire["groupId"] as? String == room && rename.wire["name"] as? String == "新群名称")
        precondition(remove.wire["action"] as? String == "remove_members" && remove.members == [extra.id, peer.id])
        let groupChat = Chat(id: room, title: "群", symbol: "", tint: 0, group: true)
        let directChat = Chat(id: peer.id, title: "朋友", symbol: "", tint: 0, group: false)
        let groupMessage = ChatMessage(id: "51", threadID: room, body: "消息", outgoing: false, timestamp: 1, groupSenderID: peer.id)
        precondition(store.profileForIncomingAvatar(groupMessage, in: groupChat) == nil)
        precondition(store.rememberGroupManagement(base, requested: room))
        precondition(store.profileForIncomingAvatar(groupMessage, in: groupChat)?.title == peer.displayName)
        precondition(store.profileForIncomingAvatar(groupMessage, in: directChat) == nil)
        precondition(store.profileForMember(owner.id, in: room) == nil && store.profileForMember("unlisted", in: room) == nil)
        let direct = ChatMessage(id: "52", threadID: peer.id, body: "消息", outgoing: false, timestamp: 1)
        precondition(store.profileForIncomingAvatar(direct, in: directChat)?.id == peer.id)
        var notice = direct
        notice.systemNoticeType = 10000
        precondition(store.profileForIncomingAvatar(notice, in: directChat) == nil)
        let outgoing = ChatMessage(id: "53", threadID: peer.id, body: "消息", outgoing: true, timestamp: 1)
        precondition(store.profileForIncomingAvatar(outgoing, in: directChat) == nil)
        precondition(!store.rememberGroupManagement(view("伪造", [owner], complete: false), requested: room))
        precondition(!store.rememberGroupManagement(view("回旧版", [owner]), requested: room))
        for request in [GroupChange(.remove, room: room, members: [owner.id]),
                        GroupChange(.add, room: room, members: ["unknown"]),
                        GroupChange(.add, room: room, members: [peer.id])] {
            let failure = await store.editGroup(request, from: base, using: driver)
            precondition(failure.status == .notSubmitted)
        }
        let wrongAccount = await store.editGroup(rename, from: base, using: ManagementDriver(store: store, disk: disk, account: "other"))
        disk.denyWrites = true
        let noDisk = await store.editGroup(rename, from: base, using: driver)
        disk.denyWrites = false
        precondition(wrongAccount.status == .notSubmitted && noDisk.status == .notSubmitted && driver.calls == 0)

        let changed = view("新群名称", [owner, admin, peer, extra], version: 2, stamp: "b")
        driver.response = { .init(.confirmed, operation: $0.operation, observed: changed) }
        let renamed = await store.editGroup(rename, from: base, using: driver)
        precondition(renamed.status == .confirmed && store.pendingGroupEdit(room) == nil)
        precondition(store.directoryMatches().first(where: { $0.id == room })?.title == "新群名称")
        precondition(store.history(room).isEmpty)

        let partial = view("新群名称", [owner, admin, extra], version: 3, stamp: "c")
        driver.response = { .init(.needsReview, operation: $0.operation, observed: partial) }
        let pending = await store.editGroup(remove, from: changed, using: driver)
        precondition(pending.status == .needsReview && store.pendingGroupEdit(room)?.change == remove)
        precondition(store.roster(for: room)?.members.map(\.id) == [owner.id, admin.id, extra.id])
        let reopened = DemoStore(liveAccount: "owner", disk: disk)
        let afterRestart = ManagementDriver(store: reopened, disk: disk)
        let noReplay = await reopened.editGroup(.init(.remove, room: room, members: [extra.id]), from: partial, using: afterRestart)
        precondition(noReplay.status == .notSubmitted && afterRestart.calls == 0)
        precondition(reopened.rememberGroupManagement(partial, requested: room) && reopened.pendingGroupEdit(room) != nil)
        let complete = view("新群名称", [owner, admin], version: 4, stamp: "d")
        precondition(reopened.rememberGroupManagement(complete, requested: room) && reopened.pendingGroupEdit(room) == nil)

        let addition = GroupChange(.add, room: room, members: [peer.id, extra.id])
        let forged = view("未授权", [owner, admin, peer, extra], id: "foreign@chatroom", version: 5, stamp: "e")
        afterRestart.response = { .init(.confirmed, operation: $0.operation, observed: forged) }
        let foreign = await reopened.editGroup(addition, from: complete, using: afterRestart)
        precondition(foreign.status == .needsReview && reopened.roster(for: room) == complete.roster)
        precondition(reopened.pendingGroupEdit(room)?.change == addition && !reopened.isKnownIdentity(forged.room))
        precondition(!reopened.rememberGroupManagement(forged, requested: room))
        print("Group management checks passed: role and room scope, write-ahead record, exact readback, partial results and no retry after reopening.")
    }
}
