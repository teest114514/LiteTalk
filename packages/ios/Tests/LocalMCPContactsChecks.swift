import Foundation

private final class MCPContactsDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class MCPContactsDriver: ContactRemovalDriver {
    let account: String
    let store: DemoStore
    let disk: MCPContactsDisk
    var calls = 0

    init(_ account: String, _ store: DemoStore, _ disk: MCPContactsDisk) {
        self.account = account
        self.store = store
        self.disk = disk
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult {
        calls += 1
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(store.ownsPendingRemoval(attempt))
        precondition(saved.reviewedContactRemovals == [.init(peer: attempt.peer, operation: attempt.operation,
                                                           status: .submitting)])
        return .init(.awaitingReadback)
    }
}

@main
@MainActor
private enum LocalMCPContactsChecks {
    static func main() async {
        let account = "fixture_self", peer = "fixture_friend", other = "other_friend", key = "remove-once"
        let disk = MCPContactsDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "4", threadID: "granted", body: "Fixture grant", outgoing: false, timestamp: 3),
                .init(id: "5", threadID: peer, body: "Keep this history", outgoing: false, timestamp: 4),
            ], deferred: [])
        }
        let history = store.history(peer)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: [account, peer, other, "business", "1@chatroom"])
        }
        precondition(store.rememberContact(.init(id: peer, displayName: "Private label",
                                                 nickname: "Public Nick", alias: "public_alias"), requested: peer))
        precondition(store.rememberContact(.init(id: "business", displayName: "Official", businessKind: .official),
                                          requested: "business"))
        let queue = LocalMCPRequests(permitted: { true })
        let service = serviceFor(store, queue, enabled: true)
        let noContacts = serviceFor(store, LocalMCPRequests(permitted: { true }), enabled: false)
        let readOnly = serviceFor(store, nil, enabled: true)
        let readGrant = list(readOnly)
        precondition(actions(noContacts).isEmpty && call(noContacts, ["action": "list"]) == nil)
        precondition(actions(readOnly) == ["list", "find", "get", "lookup"])
        precondition(actions(service) == ["list", "find", "get", "lookup", "remove", "status"])
        precondition(Set(readGrant.map { $0["username"] as! String }) == Set([peer, other]))
        let readID = readGrant.first { $0["username"] as? String == peer }!["id"] as! String
        precondition(call(readOnly, ["action": "remove", "id": readID, "idempotencyKey": key]) == nil)
        precondition(call(service, ["action": "get", "id": readID]) == nil)
        precondition(call(service, ["action": "search", "query": "public_alias"]) == nil)

        let page = call(service, ["action": "list", "limit": 1])!
        let cursor = page["nextCursor"] as! String
        precondition(call(service, ["action": "list", "limit": 1, "cursor": cursor]) != nil)
        precondition(call(service, ["action": "find", "query": "public", "limit": 1, "cursor": cursor]) == nil)
        let match = call(service, ["action": "find", "query": "nick public_alias"])!["items"] as! [[String: Any]]
        precondition(match.count == 1 && match[0]["username"] as? String == peer)
        let id = match[0]["id"] as! String
        let contact = call(service, ["action": "get", "id": id])!
        precondition(Set(contact.keys) == ["id", "username", "nickname", "alias"])
        precondition((call(service, ["action": "find", "query": "Private label"])!["items"] as! [[String: Any]]).isEmpty)
        let otherID = list(service).first { $0["username"] as? String == other }!["id"] as! String
        precondition((call(service, ["action": "lookup", "ids": [id, otherID]])!["items"] as! [[String: Any]]).count == 2)
        precondition(call(service, ["action": "lookup", "ids": [id, readID]]) == nil)
        precondition(call(service, ["action": "lookup", "ids": [id, id.lowercased()]]) == nil)
        precondition(call(service, ["action": "remove", "id": peer, "idempotencyKey": key]) == nil)

        let driver = MCPContactsDriver(account, store, disk)
        let remove = ["action": "remove", "id": id, "idempotencyKey": key]
        let staged = call(service, remove)!
        let request = UUID(uuidString: staged["requestId"] as! String)!
        let poll = ["action": "status", "requestId": request.uuidString]
        let journalPoll = ["action": "status", "idempotencyKey": key]
        let version = String(repeating: "f", count: 64)
        let member = ContactRemovalSnapshot(peer: peer, version: version, member: true)
        precondition(call(service, remove)?["requestId"] as? String == request.uuidString)
        precondition(call(service, ["action": "remove", "id": otherID, "idempotencyKey": key]) == nil)
        queue.finishRemovalCheck(request, observed: member)
        precondition(queue.begin(request, expecting: .reviewRemoval) == nil)
        precondition(call(service, poll)?["status"] as? String == "awaiting_confirmation" && call(service, journalPoll) == nil)
        precondition(queue.begin(request) != nil)
        queue.finishRemovalCheck(request, observed: member)
        precondition(call(service, poll)?["status"] as? String == "awaiting_removal_confirmation")
        precondition(store.contactRemovalAttempt(for: peer) == nil && driver.calls == 0)
        guard let approved = queue.begin(request, expecting: .reviewRemoval),
              case .removeContact(let selected, let operation) = approved.payload,
              selected == peer, approved.removalBaseline == member else { preconditionFailure("missing exact removal review") }
        let result = await store.removeContact(from: member, reviewedOperation: operation, using: driver)
        queue.finish(request, as: .removal(result.status))
        precondition(driver.calls == 1 && !store.isContactRemoved(peer))
        precondition(call(service, poll)?["status"] as? String == "awaiting_contact_readback")
        precondition(call(service, journalPoll)?["retryable"] as? Bool == false)
        precondition(call(service, ["action": "remove", "id": id, "idempotencyKey": "different"]) == nil)

        service.stop()
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let newGrant = serviceFor(reopened, LocalMCPRequests(permitted: { true }), enabled: true)
        precondition(call(newGrant, poll) == nil && call(newGrant, ["action": "get", "id": id]) == nil)
        precondition(!reopened.observeContactRemoval(.init(peer: other, version: version, member: false), requested: peer))
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], contactRemovals: [peer])
        }
        precondition(reopened.isContactRemoved(peer) && reopened.history(peer) == history)
        precondition(list(newGrant).allSatisfy { $0["username"] as? String != peer })
        precondition(call(newGrant, journalPoll)?["status"] as? String == "contact_removed")
        precondition(reopened.observeContactRemoval(member, requested: peer))
        let readdedID = list(newGrant).first { $0["username"] as? String == peer }!["id"] as! String
        precondition(call(newGrant, ["action": "remove", "id": readdedID, "idempotencyKey": key])?["existingReceipt"] as? Bool == true)
        let newDriver = MCPContactsDriver(account, reopened, disk)
        let duplicate = await reopened.removeContact(from: member, reviewedOperation: operation, using: newDriver)
        precondition(duplicate.status == .notSubmitted && newDriver.calls == 0)

        let wrongQueue = LocalMCPRequests(permitted: { true })
        let entry = try! wrongQueue.stage(.removeContact(peer: peer, operation: operation), key: "not-the-target")
        precondition(wrongQueue.begin(entry.id) != nil)
        wrongQueue.finishRemovalCheck(entry.id, observed: .init(peer: other, version: version, member: true))
        precondition(wrongQueue.status(entry.id)?.phase == .stopped && wrongQueue.begin(entry.id, expecting: .reviewRemoval) == nil)
        print("MCP contacts checks passed: scoped directory, private remarks excluded, two-step removal, durable status and retained chat.")
    }

    private static func serviceFor(_ store: DemoStore, _ queue: LocalMCPRequests?, enabled: Bool) -> LocalMCPService {
        LocalMCPService(store: store, threads: ["granted"], summaries: nil, requests: queue,
                        includeContacts: enabled, permitted: { true })!
    }

    private static func list(_ service: LocalMCPService) -> [[String: Any]] {
        call(service, ["action": "list"])!["items"] as! [[String: Any]]
    }

    private static func actions(_ service: LocalMCPService) -> [String] {
        let tools = rpc(service, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []
        let schema = tools.first(where: { $0["name"] as? String == "wechat_contacts" })?["inputSchema"] as? [String: Any]
        let fields = schema?["properties"] as? [String: Any], action = fields?["action"] as? [String: Any]
        return action?["enum"] as? [String] ?? []
    }

    private static func call(_ service: LocalMCPService, _ args: [String: Any]) -> [String: Any]? {
        var input = args
        input["accountId"] = "iphone"
        guard let result = rpc(service, "tools/call", ["name": "wechat_contacts", "arguments": input]),
              result["isError"] as? Bool != true,
              let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String
        else { return nil }
        return try! JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private static func rpc(_ service: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ]))
        guard reply.status == 200 else { return nil }
        return (try! JSONSerialization.jsonObject(with: reply.body) as? [String: Any])?["result"] as? [String: Any]
    }
}
