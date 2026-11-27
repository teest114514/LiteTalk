import Foundation

private final class MCPGroupEditDisk: InboxPersistence {
    var bytes: Data?
    var deny = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !deny else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureGroupEditDriver: GroupEditDriver {
    let account: String
    let submit: (GroupEditAttempt) -> GroupEditResult
    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult { submit(attempt) }
}

@main
@MainActor
private enum LocalMCPGroupManagementChecks {
    static func main() async throws {
        let disk = MCPGroupEditDisk()
        let account = "fixture_self", room = "selected@chatroom", other = "other@chatroom", archived = "archive@chatroom"
        let contact = "invitee"
        let store = DemoStore(liveAccount: account, disk: disk)
        let history = ChatMessage(id: "11", threadID: room, body: "Retained fixture", outgoing: false, timestamp: 1_700_000_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [history,
                .init(id: "12", threadID: other, body: "Fixture", outgoing: false, timestamp: history.timestamp),
                .init(id: "13", threadID: archived, body: "Archive", outgoing: false, timestamp: history.timestamp)
            ], deferred: [])
        }
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 3, more: false, identities: [contact, room, other, archived])
        }
        let own = GroupMember(id: account, displayName: "My name", role: .admin)
        let owner = GroupMember(id: "group_owner", displayName: "Owner", role: .owner)
        let member = GroupMember(id: "group_member", displayName: "Member")
        func group(_ thread: String, title: String, version: UInt32 = 1, stamp: Character = "a") -> GroupManagementSnapshot {
            .init(room: thread, version: String(repeating: stamp, count: 64), title: title,
                  roster: .init(room: thread, version: version, complete: true, members: [own, owner, member]),
                  canRemove: true, myName: "Mine", announcement: "Private group announcement")
        }
        let original = group(room, title: "Selected Group"), secondary = group(other, title: "Second Group")
        precondition(store.rememberGroupManagement(original, requested: room))
        precondition(store.rememberGroupManagement(secondary, requested: other))
        let originalDisk = disk.bytes
        let queue = LocalMCPRequests(permitted: { true })
        func grant(_ store: DemoStore, _ queue: LocalMCPRequests?, add: Bool = true, roster: Bool = true) -> LocalMCPService {
            LocalMCPService(store: store, threads: [room, other], summaries: nil, requests: queue,
                            includeGroupRosters: roster, includeContacts: add, includeGroupManagement: true,
                            archiveThreads: [archived], permitted: { true })!
        }
        let enabled = grant(store, queue), noContacts = grant(store, LocalMCPRequests(permitted: { true }), add: false)
        let noRoster = grant(store, queue, roster: false), readOnly = grant(store, nil)
        let tool = "wechat_manage_group"
        precondition(tools(enabled).contains(tool) && tools(noContacts).contains(tool) &&
                     !tools(noRoster).contains(tool) && !tools(readOnly).contains(tool))
        let tokens = groupIDs(enabled)
        let token = tokens["Selected Group"]!, foreign = tokens["Second Group"]!
        let archiveID = list(call(enabled, "wechat_archive_threads")!)[0]["id"] as! String
        let members = memberIDs(enabled, token)
        let foreignMembers = memberIDs(enabled, foreign)
        let invite = list(call(enabled, "wechat_contacts", ["action": "list"])!)[0]["id"] as! String
        let base: [String: Any] = ["action": "rename", "groupId": token, "name": "New Group", "idempotencyKey": "rename"]
        func request(_ changes: [String: Any] = [:], omitName: Bool = false) -> [String: Any]? {
            var args = base.merging(changes) { _, new in new }
            if omitName { args.removeValue(forKey: "name") }
            return call(enabled, tool, args)
        }
        precondition(call(noContacts, tool, ["action": "add_members", "groupId": groupIDs(noContacts)["Selected Group"]!,
                                      "contactIds": [invite], "idempotencyKey": "invite"]) == nil)
        precondition(request(["groupId": room]) == nil && request(["groupId": archiveID]) == nil)
        precondition(request(["action": "remove_members", "memberIds": [foreignMembers["Member"]!]], omitName: true) == nil)
        precondition(request(["action": "remove_members", "memberIds": [member.id]], omitName: true) == nil)
        precondition(request(["action": "add_members", "contactIds": [contact]], omitName: true) == nil)
        precondition(request(["action": "my_name", "name": " leading"]) == nil && queue.current == nil)
        let add = request(["action": "add_members", "contactIds": [invite], "idempotencyKey": "valid-add"], omitName: true)!
        let addID = uuid(add)
        precondition(queue.status(addID)?.payload == .groupEdit(.init(.add, room: room, members: [contact])))
        queue.decline(addID)
        let privilege = request(["action": "remove_members", "memberIds": [members["Owner"]!],
                                 "idempotencyKey": "owner-cannot-remove"], omitName: true)!
        let privilegeID = uuid(privilege)
        precondition(queue.begin(privilegeID) != nil)
        queue.finishGroupEditCheck(privilegeID, baseline: original, own: account, unresolved: false)
        precondition(queue.status(privilegeID)?.phase == .stopped)
        let clear = uuid(request(["action": "clear_announcement", "idempotencyKey": "clear"], omitName: true)!)
        precondition(queue.status(clear)?.payload == .groupEdit(.init(.clearAnnouncement, room: room)))
        queue.decline(clear)
        let myName = uuid(request(["action": "my_name", "name": "", "idempotencyKey": "my-name"])!)
        precondition(queue.status(myName)?.payload == .groupEdit(.init(.myName, room: room, name: "")))
        queue.decline(myName)

        let id = uuid(request()!)
        precondition(request()?["requestId"] as? String == id.uuidString && request(["name": "Different"]) == nil)
        guard case .groupEdit(let change) = queue.status(id)?.payload else { preconditionFailure("Missing group edit") }
        let forbidden = MCPFixtureGroupEditDriver(account: account) { _ in preconditionFailure("Unexpected write") }
        let denied = await store.editGroup(change, from: original, permitted: { queue.owns(id) }, using: forbidden)
        precondition(denied.status == .notSubmitted && disk.bytes == originalDisk)
        precondition(queue.begin(id) != nil)
        queue.finishGroupEditCheck(id, baseline: original, own: account, unresolved: false)
        let status = call(enabled, "xiaomei_request_status", ["requestId": id.uuidString])!
        precondition(status["status"] as? String == "awaiting_group_edit_confirmation" &&
                     Set(status.keys) == ["requestId", "status", "submitted", "retryable", "action"])
        precondition(queue.begin(id, expecting: .reviewGroupEdit) != nil && queue.begin(id) == nil)
        var writes = 0
        let send = MCPFixtureGroupEditDriver(account: account) { attempt in
            writes += 1
            precondition(store.ownsPendingGroupEdit(attempt) && attempt.expectedVersion == original.version && attempt.change == change)
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(saved.groupEditAttempts == [attempt])
            return .init(.needsReview, operation: attempt.operation)
        }
        disk.deny = true
        let noDisk = await store.editGroup(change, from: original, permitted: { queue.owns(id) }, using: send)
        disk.deny = false
        precondition(noDisk.status == .notSubmitted && writes == 0)
        let uncertain = await store.editGroup(change, from: original, permitted: { queue.owns(id) }, using: send)
        queue.finish(id, as: .groupEdit(uncertain.status))
        precondition(uncertain.status == .needsReview && writes == 1 && queue.status(id)?.groupEditBaseline == nil)
        let restored = DemoStore(liveAccount: account, disk: disk)
        let duplicate = await restored.editGroup(change, from: original, using: forbidden)
        precondition(duplicate.status == .notSubmitted && restored.pendingGroupEdit(room)?.change == change)

        let reconciled = group(room, title: "New Group", version: 2, stamp: "b")
        precondition(restored.rememberGroupManagement(reconciled, requested: room) && restored.pendingGroupEdit(room) == nil)
        let newQueue = LocalMCPRequests(permitted: { true })
        let newGrant = grant(restored, newQueue)
        let newID = groupIDs(newGrant)["New Group"]!
        let leaveID = uuid(call(newGrant, tool, ["action": "leave", "groupId": newID, "idempotencyKey": "leave"])!)
        guard let entry = newQueue.begin(leaveID), case .groupEdit(let leave) = entry.payload
        else { preconditionFailure("Missing leave request") }
        newQueue.finishGroupEditCheck(leaveID, baseline: reconciled, own: account, unresolved: false)
        precondition(newQueue.begin(leaveID, expecting: .reviewGroupEdit) != nil)
        let leaving = MCPFixtureGroupEditDriver(account: account) { attempt in
            precondition(attempt.change.kind == .leave && restored.ownsPendingGroupEdit(attempt) && !restored.canReadLocalThread(room))
            return .init(.confirmed, operation: attempt.operation, departedRoom: room)
        }
        let left = await restored.editGroup(leave, from: reconciled, permitted: { newQueue.owns(leaveID) }, using: leaving)
        newQueue.finish(leaveID, as: .groupEdit(left.status))
        precondition(left.status == .confirmed && restored.isGroupDeparted(room) && restored.history(room) == [history])
        precondition(call(newGrant, "xiaomei_request_status", ["requestId": leaveID.uuidString])?["status"] as? String == "group_edit_confirmed")
        print("LocalMCPGroupManagementChecks: exact group/member scope, two phone steps, role validation, atomic no-replay, and retained history after leave passed")
    }

    private static func uuid(_ row: [String: Any]) -> UUID { UUID(uuidString: row["requestId"] as! String)! }
    private static func list(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func groupIDs(_ grant: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: list(call(grant, "wechat_threads")!).map { ($0["title"] as! String, $0["id"] as! String) })
    }
    private static func memberIDs(_ grant: LocalMCPService, _ group: String) -> [String: String] {
        let members = call(grant, "wechat_group_info", ["groupId": group])!["members"] as! [String: Any]
        return Dictionary(uniqueKeysWithValues: list(members).map { ($0["displayName"] as! String, $0["id"] as! String) })
    }
    private static func tools(_ grant: LocalMCPService) -> [String] {
        (rpc(grant, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    private static func call(_ grant: LocalMCPService, _ name: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": name,
            "arguments": params.merging(["accountId": "iphone"]) { value, _ in value }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let rpc = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = grant.respond(to: rpc)
        guard answer.status == 200, let envelope = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
