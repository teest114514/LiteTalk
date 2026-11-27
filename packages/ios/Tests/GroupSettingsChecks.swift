import Foundation

private final class GroupSettingsDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ bytes: Data) throws { data = bytes }
}

@MainActor
private final class GroupSettingsDriver: GroupEditDriver, TextSubmissionDriver {
    let account = "owner"
    let store: DemoStore
    let disk: GroupSettingsDisk
    var calls = 0
    var response: (GroupEditAttempt) -> GroupEditResult = { .init(.needsReview, operation: $0.operation) }

    init(_ store: DemoStore, _ disk: GroupSettingsDisk) {
        self.store = store
        self.disk = disk
    }

    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult {
        calls += 1
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(saved.groupEditAttempts == [attempt])
        precondition(store.ownsPendingGroupEdit(attempt))
        if attempt.change.kind == .leave {
            precondition(!store.canMessageIdentity(attempt.change.room))
        }
        return response(attempt)
    }

    func submit(_ submission: TextSubmission) async -> TextSubmissionOutcome {
        preconditionFailure("Must not submit a send to a pending or departed group")
    }
}

@MainActor @main
private enum GroupSettingsChecks {
    static func main() async {
        let room = "group@chatroom"
        let anotherRoom = "other@chatroom"
        let disk = GroupSettingsDisk()
        let store = DemoStore(liveAccount: "owner", disk: disk)
        let driver = GroupSettingsDriver(store, disk)
        let history = ChatMessage(id: "22", threadID: room, body: "群内旧记录", outgoing: false, timestamp: 100)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: [room, anotherRoom])
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [history], deferred: [])
        }
        store.togglePin(room)
        let queued = store.enqueueText("待发送", to: room)!
        let transcript = store.history(room)
        func view(_ roomID: String = room, version: UInt32 = 1, stamp: Character = "a", ownName: String? = nil,
                  announcement: String? = nil, canClear: Bool = true) -> GroupManagementSnapshot {
            .init(room: roomID, version: String(repeating: stamp, count: 64), title: "目标群",
                  roster: .init(room: roomID, version: version, complete: true,
                                members: [.init(id: "owner", displayName: "我", role: canClear ? .owner : nil),
                                          .init(id: "peer", displayName: "朋友")]),
                  canRemove: canClear, myName: ownName, announcement: announcement)
        }
        let initial = view(ownName: "旧昵称", announcement: "第一行\n第二行")
        precondition(store.rememberGroupManagement(initial, requested: room))
        let removeName = GroupChange(.myName, room: room, name: "")
        let clear = GroupChange(.clearAnnouncement, room: room)
        let leave = GroupChange(.leave, room: room)
        precondition(removeName.wire["displayName"] as? String == "" && leave.wire["members"] == nil)
        precondition(!view().matches(clear) && !view().permits(clear, own: driver.account))
        precondition(!view(announcement: "有公告", canClear: false).permits(clear, own: driver.account))
        precondition(initial.permits(clear, own: driver.account))
        precondition(!store.rememberGroupDeparture(requested: room))

        let renamed = view(stamp: "b", ownName: "", announcement: initial.announcement)
        driver.response = { .init(.confirmed, operation: $0.operation, observed: renamed) }
        let changed = await store.editGroup(removeName, from: initial, using: driver)
        precondition(changed.status == .confirmed && changed.observed?.myName == "")

        let wiped = view(stamp: "c", ownName: "", announcement: "")
        driver.response = { .init(.confirmed, operation: $0.operation, observed: wiped) }
        let cleared = await store.editGroup(clear, from: renamed, using: driver)
        precondition(cleared.status == .confirmed && cleared.observed?.announcement == "")

        // A wrong-room receipt is uncertainty, not permission to mark either room left.
        driver.response = { .init(.confirmed, operation: $0.operation, departedRoom: anotherRoom) }
        let unverified = await store.editGroup(leave, from: wiped, using: driver)
        precondition(unverified.status == .needsReview && store.isGroupDeparturePending(room))
        precondition(!store.isGroupDeparted(room) && store.canMessageIdentity(anotherRoom))
        let reopened = DemoStore(liveAccount: "owner", disk: disk)
        let next = GroupSettingsDriver(reopened, disk)
        let noRetry = await reopened.editGroup(leave, from: wiped, using: next)
        let noSend = await reopened.submitText(queued, confirmedRecipient: room, using: next)
        precondition(noRetry.status == .notSubmitted && next.calls == 0 && !noSend)
        precondition(reopened.rememberGroupManagement(wiped, requested: room))
        precondition(reopened.isGroupDeparturePending(room) && !reopened.isGroupDeparted(room))
        precondition(reopened.rememberGroupDeparture(requested: room))
        precondition(reopened.history(room) == transcript && reopened.isPinned(room))
        precondition(reopened.isGroupDeparted(room) && !reopened.isGroupDeparturePending(room) && reopened.roster(for: room) == nil)
        precondition(reopened.directoryMatches().allSatisfy { $0.id != room } && reopened.isKnownIdentity(room))
        precondition(!reopened.canMessageIdentity(room) && reopened.enqueueText("不能发送", to: room) == nil)

        // Rejoining can only reopen sending after the exact room is positively read.
        precondition(reopened.rememberGroupManagement(view(version: 2, stamp: "d"), requested: room))
        precondition(!reopened.isGroupDeparted(room) && reopened.canMessageIdentity(room))
        let other = GroupChange(.leave, room: anotherRoom)
        next.response = { .init(.confirmed, operation: $0.operation, departedRoom: anotherRoom) }
        let quit = await reopened.editGroup(other, from: view(anotherRoom), using: next)
        precondition(quit.status == .confirmed && reopened.isGroupDeparted(anotherRoom))
        precondition(reopened.canMessageIdentity(room))
        print("Group settings checks passed: own nickname, scoped announcement, verified departure, preserved transcript, and no replay.")
    }
}
