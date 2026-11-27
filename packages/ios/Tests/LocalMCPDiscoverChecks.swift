import Foundation

private final class ContactFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPDiscoverChecks {
    static func main() async throws {
        let account = "contact_fixture", peer = "matched_peer"
        let store = DemoStore(liveAccount: account, disk: ContactFixtureDisk())
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "3", threadID: "granted", body: "fixture", outgoing: false, timestamp: 4),
            ], deferred: [])
        }
        let disk = ContactFixtureDisk()
        let journal = try FriendRequestJournal(account: account, disk: disk)
        let disabled = LocalMCPService(store: store, threads: ["granted"], summaries: nil,
                                      requests: LocalMCPRequests(permitted: { true }), permitted: { true })!
        let queue = LocalMCPRequests(permitted: { true })
        let service = LocalMCPService(store: store, threads: ["granted"], summaries: nil, requests: queue,
                                      friendSendReceipt: { journal.reviewedRecord(operation: $0) }, permitted: { true })!
        let args = ["action": "search", "query": "exact_fixture_id"]
        precondition(error(call(disabled, "wechat_contacts", args)))
        precondition(error(call(service, "wechat_contacts", ["action": "search", "query": "bad@example.com"])))
        precondition(error(call(service, "wechat_contact_request", ["action": "list"])))
        let lookup = contents(call(service, "wechat_contacts", args))
        let lookupID = UUID(uuidString: lookup["requestId"] as! String)!
        let poll = ["action": "status", "requestId": lookupID.uuidString]
        let ticket = String(repeating: "C", count: 32)
        let match = FriendDiscovery(query: args["query"]!, peer: peer, reference: ticket, validForSeconds: 600)
        queue.finishDiscovery(lookupID, match: match) // Still awaiting phone review: this is ignored.
        precondition(contents(call(service, "wechat_contacts", poll))["recipientRef"] == nil && disk.bytes == nil)
        guard let approved = queue.begin(lookupID), case .discoverFriend(let query) = approved.payload,
              query == match.query else { preconditionFailure("exact discovery query not frozen") }
        queue.finishDiscovery(lookupID, match: match)
        let known = contents(call(service, "wechat_contacts", poll))
        let ref = known["recipientRef"] as! String
        precondition(known["peer"] as? String == peer && ref != ticket && !String(describing: known).contains(ticket))
        let ticketRef = UUID(uuidString: ref)!
        precondition(queue.friendMatch(ticketRef) == match)
        precondition(queue.friendMatch(ticketRef, now: .now + .seconds(91)) == nil)
        let send = ["action": "send", "recipientRef": ref, "message": "Review this greeting", "idempotencyKey": "once"]
        precondition(error(call(service, "wechat_contact_request", send.merging(["recipientRef": ticket]) { _, value in value })))
        let preview = contents(call(service, "wechat_contact_request", send))
        let sendID = UUID(uuidString: preview["requestId"] as! String)!
        precondition(disk.bytes == nil && preview["status"] as? String == "awaiting_confirmation")
        precondition(error(call(service, "wechat_contact_request", send.merging(["message": "changed"]) { _, value in value })))
        guard let frozen = queue.begin(sendID),
              case .sendFriend(let token, let selected, let greeting, let reviewed) = frozen.payload
        else { preconditionFailure("missing exact outgoing approval") }
        precondition(queue.friendMatch(token) == match && selected == peer && greeting == send["message"])
        let receipt = try journal.begin(peer: peer, reviewed: reviewed)
        precondition((try? journal.begin(peer: peer, reviewed: reviewed)) == nil)
        try journal.finish(receipt, outcome: .rejected)
        queue.finish(sendID, as: .friend(.rejected))
        precondition(queue.friendMatch(token) == nil)
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains(greeting))
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains(ticket))

        // A different explicitly chosen request may produce later history,
        // but does not remove the idempotency record for this exact key.
        let later = try journal.begin(peer: peer)
        try journal.finish(later, outcome: .notSubmitted)
        let reopened = try FriendRequestJournal(account: account, disk: disk)
        precondition(reopened.reviewedRecord(operation: reviewed.operation)?.outcome == .rejected)
        precondition((try? reopened.begin(peer: peer, reviewed: reviewed)) == nil)
        let newGrant = LocalMCPService(store: store, threads: ["granted"], summaries: nil,
                                       requests: LocalMCPRequests(permitted: { true }),
                                       friendSendReceipt: { reopened.reviewedRecord(operation: $0) }, permitted: { true })!
        precondition(error(call(newGrant, "wechat_contact_request", send)))
        let retained = contents(call(newGrant, "wechat_contact_request", ["action": "status", "idempotencyKey": "once"]))
        precondition(retained["status"] as? String == "service_rejected" && retained["retryable"] as? Bool == false)
        let threads = contents(call(newGrant, "wechat_threads", [:]))["items"] as! [[String: Any]]
        precondition(threads.count == 1 && threads[0]["title"] as? String == "granted")
        print("MCP contact discovery checks passed: two approvals, ephemeral opaque match, exact greeting and durable duplicate prevention.")
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: String]) -> [String: Any] {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        precondition(reply.status == 200)
        return (try! JSONSerialization.jsonObject(with: reply.body) as! [String: Any])["result"] as! [String: Any]
    }

    private static func error(_ reply: [String: Any]) -> Bool { reply["isError"] as? Bool == true }
    private static func contents(_ reply: [String: Any]) -> [String: Any] {
        let block = (reply["content"] as! [[String: Any]])[0]["text"] as! String
        return try! JSONSerialization.jsonObject(with: Data(block.utf8)) as! [String: Any]
    }
}
