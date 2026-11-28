import Foundation

private final class ArchiveFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPAccountArchiveChecks {
    static func main() async throws {
        let selected = "chosen_chat", extra = "archive_chat", future = "future_chat"
        let body = "Fixture exact phrase", bytes = Data([1, 2, 3, 4])
        let first = ChatMessage(id: "11", threadID: selected, body: body, outgoing: false, timestamp: 3)
        let second = ChatMessage(id: "12", threadID: extra, body: body, outgoing: false, timestamp: 2)
        let file = ChatMessage(id: "13", threadID: extra, body: "文件", outgoing: false, timestamp: 4,
                               attachedFile: .init(name: "fixture.bin", byteCount: UInt64(bytes.count), protectedPacket: Data([5])))
        let store = DemoStore(liveAccount: "fixture_self", disk: ArchiveFixtureDisk())
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [first, second, file], deferred: [])
        }
        let unread = store.unreadCount
        let captured: Set<String> = [selected, extra]
        let noArchive = LocalMCPService(store: store, threads: [selected], summaries: nil, permitted: { true })!
        let archiveOnly = LocalMCPService(store: store, threads: [], summaries: nil, archiveThreads: captured,
                                          permitted: { true })!
        let queue = LocalMCPRequests(permitted: { true }), downloads = LocalMCPAttachmentDownloads(permitted: { true })
        let media: (ChatMessage) -> LocalMediaStatus.Observation = { row in
            row.key == file.key ? .init(ready: [.file]) : .init()
        }
        let cache: (ChatMessage, LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup = { row, variant in
            row.key == file.key && variant == .file ?
                .ready(.init(bytes: bytes, mime: "application/octet-stream", kind: .resource)) : .missing
        }
        let service = LocalMCPService(store: store, threads: [selected], summaries: nil, requests: queue,
                                      observeMedia: media, downloads: downloads, selectedDownloadsEnabled: false,
                                      archiveDownloadsEnabled: true, archiveThreads: captured, cachedArchiveMedia: cache,
                                      permitted: { true })!
        let metadataOnly = LocalMCPService(store: store, threads: [selected], summaries: nil, requests: queue,
                                          observeMedia: media, cachedMedia: cache, downloads: downloads,
                                          archiveThreads: captured, permitted: { true })!
        precondition(!tools(noArchive).contains("wechat_archive_history"))
        precondition(tools(service).isSuperset(of: ["wechat_history", "wechat_search", "wechat_archive_threads",
            "wechat_archive_history", "wechat_archive_search", "wechat_archive_message", "wechat_archive_media"]))
        precondition(call(noArchive, "wechat_archive_threads") == nil)
        precondition(rows(call(archiveOnly, "wechat_threads")).isEmpty)
        precondition(rows(call(archiveOnly, "wechat_archive_threads")).count == 2)

        let selectedID = rows(call(service, "wechat_threads"))[0]["id"] as! String
        let page = call(service, "wechat_archive_threads", ["limit": 1])!
        let cursor = page.object["nextCursor"] as! String
        precondition(page.object["scope"] as? String == "account_archive")
        precondition(rows(call(service, "wechat_archive_threads", ["cursor": cursor, "limit": 1])).count == 1)
        precondition(call(service, "wechat_threads", ["cursor": cursor]) == nil)
        let archiveThreads = rows(call(service, "wechat_archive_threads"))
        let byTitle = Dictionary(uniqueKeysWithValues: archiveThreads.map { ($0["title"] as! String, $0["id"] as! String) })
        let mainArchiveID = byTitle[selected]!, archiveID = byTitle[extra]!
        precondition(selectedID != mainArchiveID)
        let asyncHistory = await asyncCall(service, "wechat_history", ["threadId": selectedID])
        precondition(rows(asyncHistory).count == 1 && asyncHistory?.object["scope"] == nil)
        let asyncSearch = await asyncCall(service, "wechat_archive_search", ["query": "FIXTURE", "limit": 1])
        let asyncCursor = asyncSearch?.object["nextCursor"] as! String
        precondition(rows(asyncSearch).count == 1 && asyncSearch?.object["scope"] as? String == "account_archive")
        let asyncPage = await asyncCall(service, "wechat_archive_search", ["query": "FIXTURE", "cursor": asyncCursor])
        precondition(rows(asyncPage).count == 1 && messageID(rows(asyncPage)[0]) != messageID(rows(asyncSearch)[0]))
        let wrongCursor = await asyncCall(service, "wechat_search_messages", ["query": "FIXTURE", "cursor": asyncCursor])
        let wrongThread = await asyncCall(service, "wechat_history", ["threadId": archiveID])
        let wrongAccount = await asyncCall(service, "wechat_archive_search", ["query": "FIXTURE"], account: "other")
        let absentGrant = await asyncCall(noArchive, "wechat_archive_search", ["query": "FIXTURE"])
        let absentThread = await asyncCall(service, "wechat_search", ["query": "FIXTURE"])
        let invalidLimit = await asyncCall(service, "wechat_archive_search", ["query": "FIXTURE", "limit": 50])
        precondition([wrongCursor, wrongThread, wrongAccount, absentGrant, absentThread, invalidLimit].allSatisfy { $0 == nil })
        precondition(rows(call(service, "wechat_archive_threads", ["query": extra])).count == 1)
        precondition(call(service, "wechat_history", ["threadId": archiveID]) == nil)
        precondition(call(service, "wechat_archive_history", ["threadId": selectedID]) == nil)
        precondition(call(service, "wechat_search", ["query": "FIXTURE"]) == nil)
        precondition(rows(call(service, "wechat_search", ["threadId": selectedID, "query": "FIXTURE"])).count == 1)
        precondition(rows(call(service, "wechat_archive_search", ["query": "FIXTURE"])).count == 2)
        precondition(rows(call(service, "wechat_archive_search", ["threadId": archiveID, "query": "FIXTURE"])).count == 1)
        let plain = rows(call(service, "wechat_history", ["threadId": selectedID]))
        let normalID = messageID(plain[0])
        let archiveMessageID = messageID(rows(call(service, "wechat_archive_history", ["threadId": archiveID]))[0])
        precondition(call(service, "wechat_message", ["messageId": archiveMessageID]) == nil)
        precondition(call(service, "wechat_archive_message", ["messageId": normalID]) == nil)
        precondition(call(service, "wechat_archive_message", ["messageId": archiveMessageID]) != nil)
        let send = ["threadId": mainArchiveID, "text": "fixture only", "idempotencyKey": "should-not-stage"]
        precondition(call(service, "wechat_send_text", send) == nil && queue.current == nil)

        let metadataThread = rows(call(metadataOnly, "wechat_archive_threads", ["query": extra]))[0]["id"] as! String
        let metadataID = messageID(rows(call(metadataOnly, "wechat_archive_history", ["threadId": metadataThread]))[0])
        precondition(call(metadataOnly, "wechat_archive_media", ["messageId": metadataID, "includeBytes": true]) == nil)
        let cached = call(service, "wechat_archive_media", ["messageId": archiveMessageID, "includeBytes": true])!
        precondition(cached.blocks.count == 2 && cached.object["delivery"] as? String == "cached")
        let proposals: [String: Any] = ["messageId": archiveMessageID, "download": true, "variant": "file",
                                       "idempotencyKey": "review-file"]
        precondition(call(service, "wechat_media", proposals) == nil)
        let pending = call(service, "wechat_archive_media", proposals)!
        let request = UUID(uuidString: pending.object["requestId"] as! String)!
        precondition(pending.object["status"] as? String == "awaiting_confirmation" && downloads.item(request) == nil)
        guard let approved = queue.begin(request), case .downloadAttachment(let selection) = approved.payload
        else { preconditionFailure("missing archive phone review") }
        precondition(selection.scope == .archive && selection.key == file.key)
        let asset = try LocalMCPDownloadAsset(bytes: bytes, name: "fixture.bin", mime: "application/octet-stream")
        precondition(downloads.install(asset, for: selection, request: request))
        queue.finish(request, as: .attachmentReady)
        let poll = call(service, "xiaomei_request_status", ["requestId": request.uuidString])!.object
        precondition(poll["scope"] as? String == "account_archive" && poll["transferId"] as? String == request.uuidString)
        let transfer = ["messageId": archiveMessageID, "transferId": request.uuidString]
        precondition(call(service, "wechat_media", transfer) == nil)
        precondition(call(service, "wechat_archive_media", transfer)?.blocks.count == 2)
        precondition(store.unreadCount == unread)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [
                .init(id: "14", threadID: future, body: body, outgoing: false, timestamp: 5)
            ], deferred: [], recalls: [file.key])
        }
        precondition(rows(call(service, "wechat_archive_threads")).count == 2)
        precondition(rows(call(service, "wechat_archive_threads", ["query": future])).isEmpty)
        precondition(call(service, "wechat_archive_media", transfer) == nil)
        service.stop()
        precondition(call(service, "wechat_archive_threads") == nil)
        let stopped = await asyncCall(service, "wechat_archive_search", ["query": "FIXTURE"])
        precondition(stopped == nil)
        print("MCP archive checks passed: distinct scopes, cursor isolation, frozen membership, reviewed media and unchanged unread state.")
    }

    private struct Reply {
        let object: [String: Any]
        let blocks: [[String: Any]]
    }

    private static func rows(_ reply: Reply?) -> [[String: Any]] { reply?.object["items"] as! [[String: Any]] }
    private static func messageID(_ row: [String: Any]) -> String { (row["record"] as! [String: Any])["id"] as! String }

    private static func tools(_ service: LocalMCPService) -> Set<String> {
        Set((rpc(service, "tools/list", [:])!["tools"] as! [[String: Any]]).compactMap { $0["name"] as? String })
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> Reply? {
        var input = args
        input["accountId"] = "iphone"
        return toolReply(rpc(service, "tools/call", ["name": name, "arguments": input]))
    }

    private static func asyncCall(_ service: LocalMCPService, _ name: String, _ args: [String: Any],
                                  account: String = "iphone") async -> Reply? {
        var input = args
        input["accountId"] = account
        let response = await service.respondAsynchronously(to: request("tools/call", ["name": name, "arguments": input]))
        return toolReply(rpcResult(response))
    }

    private static func toolReply(_ input: [String: Any]?) -> Reply? {
        guard let result = input, result["isError"] as? Bool != true, let blocks = result["content"] as? [[String: Any]],
              let text = blocks.first?["text"] as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return nil }
        return .init(object: object, blocks: blocks)
    }

    private static func rpc(_ service: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        rpcResult(service.respond(to: request(method, params)))
    }

    private static func request(_ method: String, _ params: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ])
    }

    private static func rpcResult(_ response: (status: Int, body: Data)) -> [String: Any]? {
        guard response.status == 200, let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        else { return nil }
        return object["result"] as? [String: Any]
    }
}
