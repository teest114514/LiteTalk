import Foundation

private final class MCPRecallDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor
private final class MCPRecallFixture: TextSubmissionDriver, RecallDriver {
    let account = "mcp_recall_fixture"
    let disk: MCPRecallDisk
    var sendID = "801"
    var recallOutcome: RecallOutcome = .accepted
    var recalls = 0

    init(disk: MCPRecallDisk) { self.disk = disk }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { .accepted(sendID) }

    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome {
        recalls += 1
        let state = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(target.key.threadID == confirmedThread && confirmedThread == "peer" && target.source.account == account)
        precondition(state.recallAttempts?.contains(.init(key: target.key, sourceOperation: target.source.operation,
                                                        phase: .submitting)) == true)
        return recallOutcome
    }
}

@main
@MainActor
private enum LocalMCPRecallChecks {
    static func main() async throws {
        let disk = MCPRecallDisk()
        let transport = MCPRecallFixture(disk: disk)
        let store = DemoStore(liveAccount: transport.account, disk: disk)
        let thread = "peer"
        func message(_ id: String, _ body: String, outgoing: Bool, thread: String = "peer") -> ChatMessage {
            .init(id: id, threadID: thread, body: body, outgoing: outgoing, timestamp: Double(id)!)
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                message("21", "incoming fixture", outgoing: false),
                message("22", "unproven send", outgoing: true),
                message("23", "other conversation", outgoing: false, thread: "ungranted"),
            ], deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true })
        let service = LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue, permitted: { true })!
        let readOnly = LocalMCPService(store: store, threads: [thread], summaries: nil, permitted: { true })!
        let listed = messages(service)
        let incoming = listed["incoming fixture"]!
        let unproven = listed["unproven send"]!
        precondition(listed["other conversation"] == nil)
        for bad in [
            ["messageId": incoming], ["messageId": unproven], ["messageId": "21"],
            ["messageId": unproven, "requestId": UUID().uuidString], ["requestId": UUID().uuidString],
        ] {
            precondition(error(call(service, "wechat_recall", bad)))
        }
        precondition(error(call(readOnly, "wechat_recall", ["messageId": messages(readOnly)["incoming fixture"]!])))
        precondition(queue.current == nil && transport.recalls == 0)

        let first = await acceptedSend("reviewed first", key: "one", service: service, queue: queue, store: store, transport: transport)
        precondition(messages(service)["reviewed first"] == nil)

        let before = disk.data
        let pending = contents(call(service, "wechat_recall", ["requestId": first.uuidString]))
        let id = UUID(uuidString: pending["requestId"] as! String)!
        precondition(pending["status"] as? String == "awaiting_confirmation" && transport.recalls == 0 && disk.data == before)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [message("801", "reviewed first", outgoing: true)], deferred: [])
        }
        let synced = messages(service)["reviewed first"]!
        precondition(error(call(readOnly, "wechat_recall", ["messageId": messages(readOnly)["reviewed first"]!])))
        let same = contents(call(service, "wechat_recall", ["messageId": synced]))
        precondition(same["requestId"] as? String == id.uuidString)
        guard let entry = queue.begin(id), case .recall(let receipt, let target) = entry.payload else {
            preconditionFailure("exact request was not staged for review")
        }
        precondition(target.key == .init(threadID: thread, serverOrLocalID: "801") && receipt.serverOrLocalID.hasPrefix("local-"))
        let success = await store.requestRecall(target, from: receipt, confirmedThread: thread, using: transport)
        queue.finish(id, as: .recall(success))
        precondition(success == .accepted && transport.recalls == 1 && store.isRecalled(target.key))
        let resolved = contents(call(service, "xiaomei_request_status", ["requestId": id.uuidString]))
        precondition(resolved["status"] as? String == "recalled" && resolved["action"] as? String == "recall")
        for selector in [["requestId": first.uuidString], ["messageId": synced]] {
            let found = contents(call(service, "wechat_recall", selector))
            precondition(found["status"] as? String == "already_recalled" && found["retryable"] as? Bool == false)
        }
        precondition(queue.current == nil && transport.recalls == 1)

        transport.sendID = "802"
        transport.recallOutcome = .needsReview
        let second = await acceptedSend("reviewed second", key: "two", service: service, queue: queue, store: store, transport: transport)
        let uncertain = contents(call(service, "wechat_recall", ["requestId": second.uuidString]))
        let secondID = UUID(uuidString: uncertain["requestId"] as! String)!
        guard let entry2 = queue.begin(secondID), case .recall(let receipt2, let target2) = entry2.payload else {
            preconditionFailure("send receipt did not bind to second request")
        }
        let result = await store.requestRecall(target2, from: receipt2, confirmedThread: thread, using: transport)
        queue.finish(secondID, as: .recall(result))
        precondition(result == .needsReview && transport.recalls == 2)
        let reopened = DemoStore(liveAccount: transport.account, disk: disk)
        let recoveryQueue = LocalMCPRequests(permitted: { true })
        let restored = LocalMCPService(store: reopened, threads: [thread], summaries: nil, requests: recoveryQueue, permitted: { true })!
        precondition(error(call(restored, "wechat_recall", ["requestId": second.uuidString])))
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [message("802", "reviewed second", outgoing: true)], deferred: [])
        }
        let secondMessage = messages(restored)["reviewed second"]!
        let recorded = contents(call(restored, "wechat_recall", ["messageId": secondMessage]))
        precondition(recorded["status"] as? String == "result_uncertain" &&
                     recorded["retryable"] as? Bool == false && recoveryQueue.current == nil && transport.recalls == 2)
        print("MCP recall checks passed: scoped selectors, phone approval, correlation, confirmed recall and no uncertain replay.")
    }

    private static func acceptedSend(_ body: String, key: String, service: LocalMCPService, queue: LocalMCPRequests,
                                     store: DemoStore, transport: MCPRecallFixture) async -> UUID {
        let result = contents(call(service, "wechat_send_text", ["threadId": threadID(service), "text": body, "idempotencyKey": key]))
        let id = UUID(uuidString: result["requestId"] as! String)!
        guard let entry = queue.begin(id), case .text(let recipient, let text, let operation) = entry.payload else {
            preconditionFailure("missing send consent fixture")
        }
        let receipt = await store.submitMCPText(operation: operation, to: recipient, body: text,
                                               permitted: { queue.owns(id) }, using: transport)
        precondition(receipt == .accepted)
        queue.finish(id, as: .delivery(receipt))
        return id
    }

    private static func call(_ service: LocalMCPService, _ tool: String, _ args: [String: String]) -> [String: Any] {
        var input = args
        input["accountId"] = "iphone"
        let request = try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": input],
        ])
        let response = service.respond(to: request)
        precondition(response.status == 200)
        return (try! JSONSerialization.jsonObject(with: response.body) as! [String: Any])["result"] as! [String: Any]
    }

    private static func error(_ result: [String: Any]) -> Bool { result["isError"] as? Bool == true }

    private static func contents(_ result: [String: Any]) -> [String: Any] {
        let chunk = (result["content"] as! [[String: Any]])[0]["text"] as! String
        return try! JSONSerialization.jsonObject(with: Data(chunk.utf8)) as! [String: Any]
    }

    private static func threadID(_ service: LocalMCPService) -> String {
        (contents(call(service, "wechat_threads", [:]))["items"] as! [[String: Any]])[0]["id"] as! String
    }

    private static func messages(_ service: LocalMCPService) -> [String: String] {
        let items = contents(call(service, "wechat_messages", ["threadId": threadID(service)]))["items"] as! [[String: Any]]
        return Dictionary(uniqueKeysWithValues: items.map {
            let row = $0["record"] as! [String: Any]
            return (row["body"] as! String, row["id"] as! String)
        })
    }
}
