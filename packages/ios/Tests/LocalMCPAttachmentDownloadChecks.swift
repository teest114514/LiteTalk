import CryptoKit
import Foundation

private final class TransferFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPAttachmentDownloadChecks {
    private struct Reply {
        let details: [String: Any]
        let blocks: [[String: Any]]
    }

    static func main() async throws {
        let account = "fixture_self", thread = "fixture_chat", hidden = "not_granted"
        let source = Data((0..<(LocalMCPDownloadAsset.chunkSize + 37)).map { UInt8(truncatingIfNeeded: $0) })
        let store = DemoStore(liveAccount: account, disk: TransferFixtureDisk())
        let file = AttachedFile(name: "测试文件.bin", byteCount: UInt64(source.count), protectedPacket: Data([21, 32, 43]))
        let message = ChatMessage(id: "42", threadID: thread, body: "文件", outgoing: false, timestamp: 3, attachedFile: file)
        let another = ChatMessage(id: "43", threadID: thread, body: "文件", outgoing: false, timestamp: 2, attachedFile: file)
        let foreign = ChatMessage(id: "44", threadID: hidden, body: "文件", outgoing: false, timestamp: 3, attachedFile: file)
        let oversized = ChatMessage(id: "45", threadID: thread, body: "文件", outgoing: false, timestamp: 1,
                                    attachedFile: .init(name: "large", byteCount: UInt64(LocalMCPDownloadAsset.maximumBytes + 1),
                                                        protectedPacket: Data([1])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [message, another, foreign, oversized], deferred: [])
        }
        var consent = true
        let queue = LocalMCPRequests(permitted: { consent }), vault = LocalMCPAttachmentDownloads(permitted: { consent })
        let service = LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue,
                                      downloads: vault, permitted: { consent })!
        let noGrant = LocalMCPService(store: store, threads: [thread], summaries: nil,
                                      requests: LocalMCPRequests(permitted: { true }), permitted: { true })!
        let otherGrant = LocalMCPService(store: store, threads: [hidden], summaries: nil,
                                        downloads: LocalMCPAttachmentDownloads(permitted: { true }), permitted: { true })!
        let ids = messageIDs(service), otherID = messageIDs(otherGrant)[0], disabledID = messageIDs(noGrant)[0]
        precondition(ids.count == 3)
        let id = ids[0]
        let basic = call(noGrant, "wechat_media", ["messageId": disabledID])!
        precondition(basic.details["coverage"] as? String == "cache_only" && basic.blocks.count == 1)
        var ask: [String: Any] = ["messageId": id, "download": true, "variant": "file", "idempotencyKey": "fixture-42"]
        func attempt(_ args: [String: Any], _ changes: [String: Any]) -> Reply? {
            call(service, "wechat_media", args.merging(changes) { _, new in new })
        }
        precondition(call(noGrant, "wechat_media", ask.merging(["messageId": disabledID]) { _, new in new }) == nil)
        precondition(attempt(ask, ["messageId": otherID]) == nil)
        precondition(attempt(ask, ["messageId": ids[2]]) == nil)
        precondition(attempt(ask, ["variant": "sticker"]) == nil)
        precondition(attempt(ask, ["download": 1]) == nil)
        precondition(attempt(ask, ["includeBytes": true]) == nil)
        let staged = call(service, "wechat_media", ask)!
        let raw = staged.details["requestId"] as! String, request = UUID(uuidString: raw)!
        let frozenSource = queue.status(request)
        precondition(staged.details["status"] as? String == "awaiting_confirmation" && staged.blocks.count == 1)
        precondition(vault.item(request) == nil && vault.delivered == 0)
        precondition(attempt(ask, ["messageId": ids[1]]) == nil)
        precondition(call(service, "wechat_media", ask)?.details["requestId"] as? String == raw)
        let read: [String: Any] = ["messageId": id, "transferId": raw]
        precondition(call(service, "wechat_media", read) == nil)
        precondition(queue.begin(request)?.payload == frozenSource?.payload)
        guard let entry = queue.status(request), case .downloadAttachment(let selected) = entry.payload
        else { preconditionFailure("missing exact iPhone approval") }
        precondition(queue.owns(request) && selected.key == message.key && selected.byteCount == UInt64(source.count))
        var changed = message
        changed.attachedFile = .init(name: file.name, byteCount: file.byteCount, protectedPacket: Data([99]))
        precondition(!selected.matches(changed))
        changed.attachedFile = .init(name: file.name, byteCount: 1, protectedPacket: file.protectedPacket)
        precondition(!selected.matches(changed))

        let asset = try LocalMCPDownloadAsset(bytes: source, name: file.name, mime: "application/octet-stream")
        precondition(vault.install(asset, for: selected, request: request))
        queue.finish(request, as: .attachmentReady)
        let poll = ["requestId": raw]
        precondition(call(service, "xiaomei_request_status", poll)?.details["transferId"] as? String == raw)
        precondition(attempt(read, ["messageId": ids[1]]) == nil)
        precondition(attempt(read, ["offset": source.count]) == nil)
        precondition(attempt(read, ["offset": true]) == nil)
        let part1 = call(service, "wechat_media", read)!
        let offset = part1.details["nextOffset"] as! Int
        precondition(offset == LocalMCPDownloadAsset.chunkSize)
        let part2 = attempt(read, ["offset": offset])!
        precondition(part2.details["nextOffset"] == nil)
        let data = chunk(part1) + chunk(part2)
        precondition(data == source && vault.delivered == source.count)
        let hash = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        precondition(part1.details["sha256"] as? String == hash && part2.details["sha256"] as? String == hash)
        precondition(part1.details["representation"] as? String == "original_bytes")
        precondition(part1.details["suggestedName"] as? String == file.name)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [message.key])
        }
        precondition(call(service, "xiaomei_request_status", poll)?.details["status"] as? String == "attachment_source_unavailable")
        precondition(call(service, "wechat_media", read) == nil && vault.item(request) == nil)
        ask["messageId"] = id
        precondition(call(service, "wechat_media", ask) == nil)
        consent = false
        precondition(call(service, "wechat_media", ["messageId": id]) == nil && !vault.isAuthorized)
        service.stop()
        print("MCP attachment checks passed: exact version, phone approval, verified byte ranges, cross-grant and recall fences.")
    }

    private static func chunk(_ reply: Reply) -> Data {
        let resource = reply.blocks[1]["resource"] as! [String: Any]
        return Data(base64Encoded: resource["blob"] as! String)!
    }

    private static func messageIDs(_ service: LocalMCPService) -> [String] {
        let thread = (call(service, "wechat_threads", [:])!.details["items"] as! [[String: Any]])[0]["id"] as! String
        let messages = call(service, "wechat_messages", ["threadId": thread])!.details["items"] as! [[String: Any]]
        return messages.map { ($0["record"] as! [String: Any])["id"] as! String }
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> Reply? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let blocks = result["content"] as? [[String: Any]], let text = blocks.first?["text"] as? String,
              let details = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return .init(details: details, blocks: blocks)
    }
}
