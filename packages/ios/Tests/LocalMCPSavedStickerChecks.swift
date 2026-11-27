import Foundation

private final class MCPSavedDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denied { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main
@MainActor
private enum LocalMCPSavedStickerChecks {
    static func main() async throws {
        let one = String(repeating: "1", count: 32), two = String(repeating: "2", count: 32)
        let received = String(repeating: "3", count: 32), account = "fixture_self", peer = "fixture_peer"
        let store = DemoStore(liveAccount: account, disk: MCPSavedDisk())
        let original = ChatMessage(id: "1", threadID: peer, body: "表情", outgoing: false, timestamp: 1,
                                   attachedSticker: .init(digest: received, protectedPacket: Data([1, 2])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original], deferred: [])
        }
        let journalDisk = MCPSavedDisk()
        let journal = try StickerLibraryJournal(account: account, disk: journalDisk)
        let queue = LocalMCPRequests(permitted: { true }), shelf = LocalMCPSavedStickers(permitted: { true })
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue,
                                      savedStickers: shelf, stickerReceipt: { journal.reviewedReceipt($0) },
                                      permitted: { true })!
        let off = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, permitted: { true })!
        let otherShelf = LocalMCPSavedStickers(permitted: { true })
        let readOnly = LocalMCPService(store: store, threads: [peer], summaries: nil,
                                       savedStickers: otherShelf, permitted: { true })!
        let list = ["action": "list"]
        precondition(call(off, "wechat_stickers", list) == nil)
        precondition(call(service, "wechat_stickers", list)?["state"] as? String == "not_loaded")
        precondition(shelf.beginLoad() && !shelf.beginLoad())
        shelf.install(try saved([one, two]))
        shelf.endLoad()
        otherShelf.install(try saved([one, two]))
        let page = call(service, "wechat_stickers", ["action": "list", "limit": 1])!
        let first = (page["items"] as! [[String: Any]])[0]["id"] as! String
        let revision = page["revision"] as! String
        precondition(first != one && (page["nextOffset"] as? Int) == 1)
        precondition(call(service, "wechat_stickers", ["action": "list", "offset": 1]) == nil)
        let tail = call(service, "wechat_stickers", ["action": "list", "offset": 1, "revision": revision])!
        let second = (tail["items"] as! [[String: Any]])[0]["id"] as! String
        precondition(call(service, "wechat_stickers", ["action": "get", "stickerId": first]) != nil)
        precondition(call(readOnly, "wechat_stickers", ["action": "get", "stickerId": first]) == nil)
        precondition(call(service, "wechat_stickers", ["action": "get", "stickerId": one]) == nil)

        let remove = ["action": "remove", "stickerId": first, "revision": revision, "idempotencyKey": "remove-1"]
        precondition(call(readOnly, "wechat_stickers", remove) == nil)
        var move: [String: Any] = ["action": "move", "stickerId": first, "revision": revision, "idempotencyKey": "move-1"]
        precondition(call(service, "wechat_stickers", move) == nil)
        move["afterId"] = first
        precondition(call(service, "wechat_stickers", move) == nil)
        move["afterId"] = second
        let staged = call(service, "wechat_stickers", move)!
        let request = UUID(uuidString: staged["requestId"] as! String)!
        precondition(staged["status"] as? String == "awaiting_confirmation" && journalDisk.bytes == nil)
        guard let selected = queue.begin(request), case .savedSticker(let proposal) = selected.payload
        else { preconditionFailure("missing phone confirmation") }
        precondition(proposal.expected == [one, two] && proposal.edit == .move(one, after: two))
        journalDisk.denied = true
        precondition((try? journal.begin(proposal.edit, reviewedOperation: proposal.operation)) == nil)
        journalDisk.denied = false
        let record = try journal.begin(proposal.edit, reviewedOperation: proposal.operation)
        try journal.finish(record, with: .needsReview)
        queue.finish(request, as: .uncertain)
        let status = ["action": "status", "idempotencyKey": "move-1"]
        precondition(call(service, "wechat_stickers", status)?["status"] as? String == "result_uncertain")
        let reordered = try saved([two, one])
        try journal.reconcile(reordered)
        shelf.install(reordered)
        precondition(call(service, "wechat_stickers", remove) == nil)
        precondition(call(service, "wechat_stickers", status)?["status"] as? String == "saved_stickers_updated")
        let reopened = try StickerLibraryJournal(account: account, disk: journalDisk)
        precondition(reopened.reviewedReceipt(proposal.operation)?.outcome == .accepted)
        precondition((try? reopened.begin(proposal.edit, reviewedOperation: proposal.operation)) == nil)

        let thread = (call(service, "wechat_threads", [:])!["items"] as! [[String: Any]])[0]["id"] as! String
        let messages = call(service, "wechat_messages", ["threadId": thread])!["items"] as! [[String: Any]]
        precondition(messages.count == 1)
        let source = messages[0]["record"] as! [String: Any]
        let add = ["action": "add", "messageId": source["id"] as! String, "idempotencyKey": "add-1"]
        let addRequest = UUID(uuidString: call(service, "wechat_stickers", add)!["requestId"] as! String)!
        guard let addition = queue.status(addRequest), case .savedSticker(let addReview) = addition.payload
        else { preconditionFailure("missing add proposal") }
        precondition(addReview.original == original.key && addReview.edit == .save(received) && addReview.expected == nil)
        service.stop()
        precondition(shelf.snapshot == nil && queue.begin(addRequest) == nil)
        print("Saved sticker MCP checks passed: opt-in, private opaque IDs, order revisions, exact received source, and no duplicate mutation after restart.")
    }

    private static func saved(_ ids: [String]) throws -> StickerLibraryResult {
        try JSONDecoder().decode(StickerLibraryResult.self, from: JSONSerialization.data(withJSONObject: ["saved": ids]))
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> [String: Any]? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try! JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let block = (result["content"] as? [[String: Any]])?.first, let message = block["text"] as? String
        else { return nil }
        return try! JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
    }
}
