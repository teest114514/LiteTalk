import Foundation

private final class MCPGroupCreationDisk: InboxPersistence {
    var bytes: Data?
    var blocked = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if blocked { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureGroupCreationDriver: GroupCreationDriver {
    let account: String
    let submit: (GroupCreationAttempt) -> GroupCreationResult
    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult { submit(attempt) }
}

@main
@MainActor
private enum LocalMCPGroupCreationChecks {
    static func main() async throws {
        let account = "fixture_self", a = "fixture_a", b = "fixture_b", c = "fixture_c", thread = "selected@chatroom"
        let disk = MCPGroupCreationDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "10", threadID: thread, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 3, rooms: 1, more: false, identities: [account, a, b, c, thread])
        }
        let initial = disk.bytes
        let queue = LocalMCPRequests(permitted: { true })
        func grant(_ store: DemoStore, _ queue: LocalMCPRequests?, contacts: Bool = true, creation: Bool = true) -> LocalMCPService {
            LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue, includeContacts: contacts,
                            includeGroupCreation: creation, permitted: { true })!
        }
        let enabled = grant(store, queue), readOnly = grant(store, nil)
        let noContacts = grant(store, queue, contacts: false), disabled = grant(store, queue, creation: false)
        let tool = "wechat_create_group"
        precondition(tools(enabled).contains(tool) && [readOnly, noContacts, disabled].allSatisfy { !tools($0).contains(tool) })
        let ids = contactIDs(enabled)
        precondition(Set(ids.keys) == Set([a, b, c]))
        let aID = ids[a]!, bID = ids[b]!, cID = ids[c]!
        let foreign = contactIDs(readOnly)[a]!
        let selectedThread = items(call(enabled, "wechat_threads", [:])!)[0]["id"] as! String
        let args: [String: Any] = ["contactIds": [bID, aID], "name": "Fixture Group", "idempotencyKey": "create-once"]
        for bad: [String: Any] in [
            ["contactIds": [aID]], ["contactIds": [aID, aID.lowercased()]], ["contactIds": [aID, foreign]],
            ["contactIds": [a, b]], ["contactIds": [aID, selectedThread]], ["contactIds": Array(repeating: bID, count: 41)],
            ["name": "bad\u{202E}name"], ["name": " trailing "], ["threadId": selectedThread]
        ] {
            precondition(call(enabled, tool, args.merging(bad) { _, new in new }) == nil && queue.current == nil)
        }
        let proposal = call(enabled, tool, args)!
        let id = UUID(uuidString: proposal["requestId"] as! String)!
        precondition(proposal["status"] as? String == "awaiting_confirmation" && disk.bytes == initial)
        precondition(call(enabled, tool, args.merging(["contactIds": [aID, bID]]) { _, new in new })?["requestId"] as? String == id.uuidString)
        precondition(call(enabled, tool, args.merging(["name": "Changed"]) { _, new in new }) == nil)
        guard case .createGroup(let draft, let operation) = queue.status(id)?.payload else { preconditionFailure("Missing group draft") }
        precondition(draft.members == [a, b])
        let deny = MCPFixtureGroupCreationDriver(account: account) { _ in preconditionFailure("Unexpected write") }
        let unapproved = await store.createGroup(draft, reviewedOperation: operation, permitted: { queue.owns(id) }, using: deny)
        precondition(unapproved.status == .notSubmitted && disk.bytes == initial)
        precondition(queue.begin(id) != nil && queue.begin(id) == nil)
        var dispatched = 0
        let driver = MCPFixtureGroupCreationDriver(account: account) { attempt in
            dispatched += 1
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(store.ownsPendingGroupCreation(attempt) && attempt.draft == draft && attempt.operation == operation)
            precondition(saved.pendingGroupCreations == [attempt] && saved.reviewedGroupCreations?.first?.status == .needsReview)
            return .init(.created, operation: operation, roomID: "created@chatroom", name: draft.name, reportedMembers: 1)
        }
        disk.blocked = true
        let noCommit = await store.createGroup(draft, reviewedOperation: operation, permitted: { queue.owns(id) }, using: driver)
        disk.blocked = false
        precondition(noCommit.status == .notSubmitted && dispatched == 0)
        let accepted = await store.createGroup(draft, reviewedOperation: operation, permitted: { queue.owns(id) }, using: driver)
        queue.finish(id, as: .groupCreation(accepted.status))
        precondition(accepted.status == .created && store.isKnownIdentity("created@chatroom") && dispatched == 1)
        precondition(items(call(enabled, "wechat_threads", [:])!).count == 1)
        let receipt = call(enabled, "xiaomei_request_status", ["requestId": id.uuidString])!
        precondition(receipt["status"] as? String == "group_created" && receipt["roomId"] == nil &&
                     receipt["groupId"] == nil && receipt["retryable"] as? Bool == false)

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let secondQueue = LocalMCPRequests(permitted: { true })
        let fresh = grant(reopened, secondQueue)
        let freshIDs = contactIDs(fresh)
        let rerun = args.merging(["contactIds": [freshIDs[a]!, freshIDs[b]!]]) { _, new in new }
        let prior = call(fresh, tool, rerun)
        precondition(prior?["status"] as? String == "group_created" && prior?["existingReceipt"] as? Bool == true)
        precondition(call(fresh, tool, rerun.merging(["name": "Changed"]) { _, new in new }) == nil)
        let duplicate = await reopened.createGroup(draft, reviewedOperation: operation, using: deny)
        precondition(duplicate.status == .notSubmitted && secondQueue.current == nil && dispatched == 1)

        let nextArgs: [String: Any] = ["contactIds": [freshIDs[a]!, freshIDs[c]!], "idempotencyKey": "lost-receipt"]
        let nextID = UUID(uuidString: call(fresh, tool, nextArgs)!["requestId"] as! String)!
        guard let next = secondQueue.begin(nextID), case .createGroup(let uncertainDraft, let nextOperation) = next.payload
        else { preconditionFailure("Missing second draft") }
        let dropped = MCPFixtureGroupCreationDriver(account: account) { attempt in
            dispatched += 1
            disk.blocked = true // Send accepted; disk cannot save the receipt.
            return .init(.created, operation: attempt.operation, roomID: "unconfirmed@chatroom", reportedMembers: 2)
        }
        let uncertain = await reopened.createGroup(uncertainDraft, reviewedOperation: nextOperation,
                                                    permitted: { secondQueue.owns(nextID) }, using: dropped)
        disk.blocked = false
        precondition(uncertain.status == .needsReview && dispatched == 2)
        let settled = DemoStore(liveAccount: account, disk: disk)
        let settledQueue = LocalMCPRequests(permitted: { true })
        let resumed = grant(settled, settledQueue)
        let resumedIDs = contactIDs(resumed)
        let resumedArgs: [String: Any] = ["contactIds": [resumedIDs[c]!, resumedIDs[a]!], "idempotencyKey": "lost-receipt"]
        precondition(call(resumed, tool, resumedArgs)?["status"] as? String == "result_uncertain")
        precondition(call(resumed, tool, resumedArgs.merging(["idempotencyKey": "different-key", "name": "Different title"]) { _, new in new }) == nil)
        let renamed = GroupCreationDraft(members: [a, c], name: "Different title")
        let noReplay = await settled.createGroup(renamed, using: deny)
        precondition(noReplay.status == .notSubmitted && settledQueue.current == nil && !settled.isKnownIdentity("unconfirmed@chatroom"))
        precondition(cID != freshIDs[c]!)
        print("LocalMCPGroupCreationChecks: exact consent, protected receipts, new-room grant isolation and no replay after reopen passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func contactIDs(_ grant: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items(call(grant, "wechat_contacts", ["action": "list"])!).map {
            ($0["username"] as! String, $0["id"] as! String)
        })
    }
    private static func tools(_ grant: LocalMCPService) -> [String] {
        (rpc(grant, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    private static func call(_ grant: LocalMCPService, _ name: String, _ args: [String: Any]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": name,
            "arguments": args.merging(["accountId": "iphone"]) { value, _ in value }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let input = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = grant.respond(to: input)
        guard answer.status == 200, let envelope = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
