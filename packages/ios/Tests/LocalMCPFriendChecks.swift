import Foundation

private final class MCPFriendDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class MCPFriendDriver: FriendAcceptanceDriver {
    let account = "friend_fixture"
    let store: DemoStore
    let disk: MCPFriendDisk
    var calls = 0
    init(store: DemoStore, disk: MCPFriendDisk) { self.store = store; self.disk = disk }

    func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                privacy: FriendPrivacy) async -> FriendRequestOutcome {
        calls += 1
        let state = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(record.peer == "new_peer" && record.matches(request) && privacy.chatsOnly)
        precondition(state.friendAcceptances?.contains(record) == true && store.ownsPendingAcceptance(record, request: request))
        return .accepted
    }
}

@main
@MainActor
private enum LocalMCPFriendChecks {
    static func main() async throws {
        let account = "friend_fixture"
        let now = UInt32(Date().timeIntervalSince1970.rounded(.down))
        let disk = MCPFriendDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        func event(_ peer: String, _ id: String, time: UInt32, incoming: Bool = true,
                   greeting: String = "fixture hello") -> IncomingFriendEvent {
            let packet = Data(("private fixture " + peer + id).utf8)
            return .init(peer: peer, serverID: id, timestamp: time, greeting: greeting, incoming: incoming, eligible: incoming,
                         sourceHash: ForwardedRecord.hash(packet), protectedPacket: incoming ? packet : nil)
        }
        let original = event("new_peer", "11", time: now - 30)
        let expired = event("expired_peer", "12", time: now - 260_000)
        let long = String(repeating: "你好", count: 200)
        let outgoing = event("sent_peer", "13", time: now - 60, incoming: false, greeting: long)
        let new = event("new_peer", "14", time: now - 10, greeting: "new version")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false,
                  messages: [.init(id: "1", threadID: "granted", body: "fixture", outgoing: false, timestamp: 1)],
                  deferred: [], friendRequests: [original, expired, outgoing])
        }
        let initial = disk.bytes
        let basicQueue = LocalMCPRequests(permitted: { true })
        let basic = LocalMCPService(store: store, threads: ["granted"], summaries: nil, requests: basicQueue, permitted: { true })!
        precondition(!tools(basic).contains("wechat_contact_request"))
        precondition(error(call(basic, ["action": "list"])))

        let readOnly = LocalMCPService(store: store, threads: ["granted"], summaries: nil,
                                      includeFriendRequests: true, permitted: { true })!
        let roID = (contents(call(readOnly, ["action": "list", "actionable": true]))["items"] as! [[String: Any]])[0]["id"] as! String
        precondition(error(call(readOnly, ["action": "accept", "id": roID])))

        let queue = LocalMCPRequests(permitted: { true })
        let service = LocalMCPService(store: store, threads: ["granted"], summaries: nil, requests: queue,
                                      includeFriendRequests: true, permitted: { true })!
        precondition(tools(service).contains("wechat_contact_request"))
        let first = contents(call(service, ["action": "list", "limit": 1]))
        let firstRow = (first["items"] as! [[String: Any]])[0]
        let token = firstRow["id"] as! String
        let next = first["nextCursor"] as! String
        precondition(firstRow["peer"] as? String == original.peer && firstRow["actionable"] as? Bool == true)
        precondition(error(call(service, ["action": "list", "cursor": next, "direction": "outgoing"])))
        precondition(error(call(service, ["action": "get", "id": roID])))
        let sent = (contents(call(service, ["action": "list", "cursor": next]))["items"] as! [[String: Any]])
        let sentRow = sent.first { $0["direction"] as? String == "outgoing" }!
        let sentID = sentRow["id"] as! String
        precondition(sentRow["greetingTruncated"] as? Bool == true)
        precondition(contents(call(service, ["action": "get", "id": sentID]))["greeting"] as? String == long)
        precondition(error(call(service, ["action": "accept", "id": sentID])))
        let expiredID = sent.first { $0["peer"] as? String == "expired_peer" }!["id"] as! String
        precondition(error(call(service, ["action": "accept", "id": expiredID])))
        precondition(!String(describing: first).contains(original.protectedPacket!.base64EncodedString()))
        let request = contents(call(service, ["action": "accept", "id": token]))
        let requestID = UUID(uuidString: request["requestId"] as! String)!
        precondition(contents(call(service, ["action": "accept", "id": token]))["requestId"] as? String == requestID.uuidString)
        precondition(disk.bytes == initial)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], friendRequests: [new])
        }
        precondition(store.reviewedFriendRequest(FriendAcceptanceSelection(original)) == nil)
        queue.decline(requestID)
        precondition(error(call(service, ["action": "accept", "id": token])))
        let active = (contents(call(service, ["action": "list", "actionable": true]))["items"] as! [[String: Any]])
        precondition(active.count == 1 && active[0]["greeting"] as? String == "new version")
        let activeID = active[0]["id"] as! String
        let acceptedRequest = contents(call(service, ["action": "accept", "id": activeID]))
        let approval = UUID(uuidString: acceptedRequest["requestId"] as! String)!
        guard let pending = queue.begin(approval), case .acceptFriend(let selection) = pending.payload,
              let frozen = store.reviewedFriendRequest(selection)
        else { preconditionFailure("missing reviewed incoming request") }
        let transport = MCPFriendDriver(store: store, disk: disk)
        let outcome = await store.acceptFriend(frozen, privacy: .init(chatsOnly: true), using: transport)
        queue.finish(approval, as: .friend(outcome))
        precondition(outcome == .accepted && transport.calls == 1)
        let settled = contents(call(service, ["action": "status", "operationId": approval.uuidString]))
        precondition(settled["submitted"] as? Bool == true && settled["retryable"] as? Bool == false)
        let duplicate = contents(call(service, ["action": "accept", "id": activeID]))
        precondition(duplicate["existingReceipt"] as? Bool == true && queue.current == nil)
        let threads = contents(invoke(service, tool: "wechat_threads", ["accountId": "iphone"]))["items"] as! [[String: Any]]
        precondition(threads.count == 1 && threads[0]["title"] as? String == "granted")
        print("MCP friend checks passed: separate gate, scoped tokens, request redaction, stale approval and no duplicate acceptance.")
    }

    private static func tools(_ service: LocalMCPService) -> String {
        String(decoding: service.respond(to: Data(#"{"jsonrpc":"2.0","method":"tools/list","id":1}"#.utf8)).body, as: UTF8.self)
    }

    private static func call(_ service: LocalMCPService, _ args: [String: Any]) -> [String: Any] {
        var fields = args
        fields["accountId"] = "iphone"
        return invoke(service, tool: "wechat_contact_request", fields)
    }

    private static func invoke(_ service: LocalMCPService, tool: String, _ args: [String: Any]) -> [String: Any] {
        let request = try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "tools/call", "id": 1, "params": ["name": tool, "arguments": args],
        ])
        let response = service.respond(to: request)
        precondition(response.status == 200)
        return (try! JSONSerialization.jsonObject(with: response.body) as! [String: Any])["result"] as! [String: Any]
    }

    private static func error(_ value: [String: Any]) -> Bool { value["isError"] as? Bool == true }
    private static func contents(_ value: [String: Any]) -> [String: Any] {
        let data = (value["content"] as! [[String: Any]])[0]["text"] as! String
        return try! JSONSerialization.jsonObject(with: Data(data.utf8)) as! [String: Any]
    }
}
