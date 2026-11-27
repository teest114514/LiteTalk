import Foundation

private final class ShareDisk: InboxPersistence {
    var bytes: Data?
    var reject = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class ShareDriver: LinkSubmissionDriver {
    let account = "share_fixture"
    let store: DemoStore
    let disk: ShareDisk
    var calls = 0
    var interruptReceipt = false

    init(store: DemoStore, disk: ShareDisk) { self.store = store; self.disk = disk }

    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let active = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(intent.confirmedRecipient == "chosen_peer" && store.ownsPendingLink(intent))
        precondition(active.messages.contains {
            $0.delivery == intent.delivery && $0.attachedLink == intent.card &&
                $0.delivery?.mcpShareFingerprint == intent.card.reviewFingerprint
        })
        if interruptReceipt { disk.reject = true }
        return .accepted(String(800 + calls))
    }
}

@main
@MainActor
private enum LocalMCPShareChecks {
    static func main() async throws {
        let account = "share_fixture", peer = "chosen_peer"
        let disk = ShareDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "1", threadID: peer, body: "fixture", outgoing: false, timestamp: 1),
                .init(id: "2", threadID: "out_of_scope", body: "fixture", outgoing: false, timestamp: 2),
            ], deferred: [])
        }
        let before = disk.bytes
        let plain = LocalMCPService(store: store, threads: [peer], summaries: nil, permitted: { true })!
        let queue = LocalMCPRequests(permitted: { true })
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, permitted: { true })!
        let threadId = thread(service)
        let arguments = [
            "threadId": threadId, "title": "Reviewed sample", "url": "https://example.com/sample",
            "description": "Plain excerpt", "thumbnailUrl": "https://example.com/cover.jpg",
            "idempotencyKey": "reviewed-link-one",
        ]
        precondition(call(plain, "wechat_send_share", arguments.merging(["threadId": thread(plain)]) { _, new in new })["isError"] as? Bool == true)
        for invalid in [["url": "file:///private/secret"], ["thumbnailUrl": "http://127.0.0.1/cover.jpg"],
                        ["threadId": "out_of_scope"]] {
            precondition(call(service, "wechat_send_share", arguments.merging(invalid) { _, new in new })["isError"] as? Bool == true)
        }
        let offered = content(call(service, "wechat_send_share", arguments))
        let id = UUID(uuidString: offered["requestId"] as! String)!
        precondition(offered["status"] as? String == "awaiting_confirmation" && disk.bytes == before)
        precondition(content(call(service, "wechat_send_share", arguments))["requestId"] as? String == id.uuidString)
        precondition(call(service, "wechat_send_share", arguments.merging(["title": "Changed"]) { _, new in new })["isError"] as? Bool == true)
        guard case .share(let target, let card, let operation)? = queue.current?.payload else {
            preconditionFailure("a share must become an immutable approval request")
        }
        precondition(target == peer && operation != LocalMCPRequests.operation(account: account, key: arguments["idempotencyKey"]!))
        let driver = ShareDriver(store: store, disk: disk)
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let unapproved = await store.submitMCPShare(operation: operation, to: peer, card: card,
                                                    permitted: { queue.owns(id) }, using: driver, now: clock)
        precondition(unapproved == nil && driver.calls == 0)
        precondition(queue.begin(id) != nil)
        disk.reject = true
        let notSaved = await store.submitMCPShare(operation: operation, to: peer, card: card,
                                                  permitted: { queue.owns(id) }, using: driver, now: clock)
        precondition(notSaved == nil && driver.calls == 0 && disk.bytes == before)
        disk.reject = false
        let accepted = await store.submitMCPShare(operation: operation, to: peer, card: card,
                                                  permitted: { queue.owns(id) }, using: driver, now: clock)
        queue.finish(id, as: .delivery(accepted))
        precondition(accepted == .accepted && driver.calls == 1)
        precondition(content(call(service, "xiaomei_request_status", ["requestId": id.uuidString]))["submitted"] as? Bool == true)

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let nextQueue = LocalMCPRequests(permitted: { true })
        let resumed = LocalMCPService(store: reopened, threads: [peer], summaries: nil, requests: nextQueue, permitted: { true })!
        let same = arguments.merging(["threadId": thread(resumed)]) { _, new in new }
        let replay = content(call(resumed, "wechat_send_share", same))
        precondition(replay["existingReceipt"] as? Bool == true && replay["submitted"] as? Bool == true && nextQueue.current == nil)
        precondition(call(resumed, "wechat_send_share", same.merging(["thumbnailUrl": "https://example.com/different.jpg"]) { _, new in new })["isError"] as? Bool == true)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [],
                  recalls: [MessageKey(threadID: peer, serverOrLocalID: "801")])
        }
        precondition(reopened.snapshot.messages.first { $0.delivery?.operation == operation }?.attachedLink == nil)
        precondition(reopened.mcpShareReceipt(operation: operation, to: peer, card: card) == .recorded(.accepted))
        precondition(content(call(resumed, "wechat_send_share", same))["submitted"] as? Bool == true && nextQueue.current == nil)

        let pendingDriver = ShareDriver(store: reopened, disk: disk)
        pendingDriver.interruptReceipt = true
        let uncertainOperation = LocalMCPRequests.operation(account: account, key: "broken-receipt", kind: .share)
        let uncertain = await reopened.submitMCPShare(operation: uncertainOperation, to: peer, card: card,
                                                       permitted: { true }, using: pendingDriver, now: clock)
        precondition(uncertain == .needsReview && pendingDriver.calls == 1)
        disk.reject = false
        let recovered = DemoStore(liveAccount: account, disk: disk)
        let repeated = await recovered.submitMCPShare(operation: uncertainOperation, to: peer, card: card,
                                                       permitted: { true }, using: pendingDriver, now: clock)
        precondition(repeated == .needsReview && pendingDriver.calls == 1)
        print("MCP share checks passed: approval, recipient scope, exact card, durable deduplication, recall and uncertain receipt.")
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ arguments: [String: String]) -> [String: Any] {
        var args = arguments
        args["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args],
        ]))
        precondition(reply.status == 200)
        let object = try! JSONSerialization.jsonObject(with: reply.body) as! [String: Any]
        return object["result"] as! [String: Any]
    }

    private static func content(_ reply: [String: Any]) -> [String: Any] {
        let result = (reply["content"] as! [[String: Any]])[0]["text"] as! String
        return try! JSONSerialization.jsonObject(with: Data(result.utf8)) as! [String: Any]
    }

    private static func thread(_ service: LocalMCPService) -> String {
        let result = content(call(service, "wechat_threads", [:]))
        return (result["items"] as! [[String: Any]])[0]["id"] as! String
    }
}
