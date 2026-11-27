import Foundation

private final class MCPMediaDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPMediaChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--batch-only") {
            await checkBatch()
            return
        }
        let disk = MCPMediaDisk()
        let store = DemoStore(liveAccount: "mcp_media_fixture", disk: disk)
        let peer = "chosen_peer"
        let protected = Data("private descriptor".utf8)
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let preview = try await PicturePreviewPayload.still(jpeg, limited: false).presentation()
        let payload = Data("binary sample".utf8)
        let file = AttachedFile(name: "fixture.bin", byteCount: UInt64(payload.count), protectedPacket: protected)
        let staged = try AttachmentStaging(file: file)
        try staged.writeVerifiedPayload(payload, maximum: 1_024)
        let pictureRow = ChatMessage(id: "41", threadID: peer, body: "图片", outgoing: false, timestamp: 41,
                                     attachedImage: .init(variants: [.thumbnail, .standard], protectedPacket: protected))
        let fileRow = ChatMessage(id: "42", threadID: peer, body: "文件", outgoing: false, timestamp: 42, attachedFile: file)
        let foreign = ChatMessage(id: "43", threadID: "other", body: "outside grant", outgoing: false, timestamp: 43)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [pictureRow, fileRow, foreign], deferred: [])
        }
        let unchanged = disk.bytes
        let observe = { (row: ChatMessage) -> LocalMediaStatus.Observation in
            var observation = LocalMediaStatus.Observation()
            if row.key == pictureRow.key { observation.ready = [.standardImage] }
            if row.key == fileRow.key { observation.ready = [.file] }
            return observation
        }

        let plain = LocalMCPService(store: store, threads: [peer], summaries: nil,
                                    observeMedia: observe, permitted: { true })!
        let plainIDs = messageIDs(plain)
        let plainPhoto = plainIDs["image"]!
        let metadata = call(plain, "wechat_message", ["messageId": plainPhoto])
        precondition(blocks(metadata).count == 1 && content(metadata)["media"] != nil)
        precondition(call(plain, "wechat_media", ["messageId": plainPhoto, "includeBytes": true])["isError"] as? Bool == true)

        var reads: [LocalMediaStatus.Variant] = []
        var allowed = true
        var revokeDuringCopy = false
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil,
                                      observeMedia: observe, cachedMedia: { row, variant in
            reads.append(variant)
            if revokeDuringCopy { allowed = false }
            if row.key == pictureRow.key, variant == .standardImage {
                return LocalMCPMediaCopy.read(.preview(preview))
            }
            if row.key == fileRow.key, variant == .file { return LocalMCPMediaCopy.read(.file(staged)) }
            return .missing
        }, permitted: { allowed })!
        let tokens = messageIDs(service)
        let photo = tokens["image"]!, attachment = tokens["file"]!
        for invalid in [plainPhoto, "41", UUID().uuidString] {
            precondition(call(service, "wechat_message", ["messageId": invalid])["isError"] as? Bool == true)
        }
        let status = call(service, "wechat_media", ["messageId": photo])
        precondition(content(status)["state"] as? String == "ready" && reads.isEmpty && blocks(status).count == 1)
        let strict = call(service, "wechat_media", ["messageId": photo, "variant": "thumbnail", "includeBytes": true])
        precondition(content(strict)["delivery"] as? String == "not_cached" && reads.isEmpty)
        let delivered = call(service, "wechat_media", ["messageId": photo, "includeBytes": true])
        let image = blocks(delivered)[1]
        let imageData = Data(base64Encoded: image["data"] as! String)!
        precondition(image["type"] as? String == "image" && imageData.starts(with: [0xff, 0xd8, 0xff]))
        let decoded = try await PicturePreviewPayload.still(imageData, limited: false).presentation()
        precondition(decoded.images.count == 1)
        let resource = call(service, "wechat_media", ["messageId": attachment, "includeBytes": true])
        let inner = blocks(resource)[1]["resource"] as! [String: Any]
        precondition(inner["uri"] as? String == "xiaomei-cache:\(attachment)/file")
        precondition(Data(base64Encoded: inner["blob"] as! String) == payload)
        precondition(reads == [.standardImage, .file] && disk.bytes == unchanged)
        precondition(!String(describing: resource).contains(staged.url.path))
        precondition(!String(describing: metadata).contains(protected.base64EncodedString()))
        precondition(call(service, "wechat_media", ["messageId": photo, "download": true])["isError"] as? Bool == true)

        // Staging data with the right name and length cannot substitute for the verified inode.
        let replacement = staged.url.deletingLastPathComponent().appendingPathComponent("replacement.bin")
        try FileManager.default.moveItem(at: staged.url, to: replacement)
        try Data(repeating: 9, count: payload.count).write(to: staged.url)
        guard case .missing = LocalMCPMediaCopy.read(.file(staged)) else {
            preconditionFailure("a changed private file must not be returned")
        }
        let large = LocalMCPMediaCopy.maximumBytes + 1
        let oversized = try AttachmentStaging(name: "large.bin", boundary: .exact(UInt64(large)), readable: true)
        try oversized.writeVerifiedPayload(Data(count: large), maximum: large)
        guard case .tooLarge = LocalMCPMediaCopy.read(.file(oversized)) else { preconditionFailure("limit ignored") }

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [fileRow.key])
        }
        let recalled = call(service, "wechat_media", ["messageId": attachment, "includeBytes": true])
        precondition(content(recalled)["delivery"] as? String == "recalled" && reads.count == 2)
        precondition(call(service, "wechat_message", ["messageId": attachment])["isError"] as? Bool == true)
        revokeDuringCopy = true
        let revoked = call(service, "wechat_media", ["messageId": photo, "includeBytes": true])
        precondition(revoked["isError"] as? Bool == true && blocks(revoked).count == 1)
        print("MCP media checks passed: exact message IDs, per-grant opt-in, strict variants, verified copy/size, recall and revocation.")
    }

    private static func checkBatch() async {
        let disk = MCPMediaDisk()
        let store = DemoStore(liveAccount: "batch_fixture", disk: disk)
        let peer = "selected_peer", other = "archive_peer"
        let evidence = Data("fixture private file evidence".utf8)
        let file = ChatMessage(id: "101", threadID: peer, body: "文件", outgoing: false, timestamp: 100,
                               attachedFile: .init(name: "fixture.bin", byteCount: 24, protectedPacket: evidence))
        let photo = ChatMessage(id: "102", threadID: peer, body: "图片", outgoing: false, timestamp: 101,
                                attachedImage: .init(variants: [.standard], protectedPacket: evidence))
        let archivePhoto = ChatMessage(id: "103", threadID: other, body: "图片", outgoing: false, timestamp: 102,
                                       attachedImage: .init(variants: [.standard], protectedPacket: evidence))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [file, photo, archivePhoto], deferred: [])
        }
        let persisted = disk.bytes
        let unread = store.unreadCount
        var allowed = true
        var revokeWhileObserving = false
        var byteReads = 0
        let shared = { (_: ChatMessage, _: LocalMediaStatus.Variant) -> LocalMCPMediaCopy.Lookup in
            byteReads += 1
            return .missing
        }
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil, observeMedia: { row in
            if revokeWhileObserving { allowed = false }
            return row.key == file.key ? .init(ready: [.file]) : .init()
        }, cachedMedia: shared, archiveThreads: [other], cachedArchiveMedia: shared, permitted: { allowed })!
        let ids = messageIDs(service)
        let fileID = ids["file"]!, photoID = ids["image"]!, unknown = UUID().uuidString.lowercased()
        let threads = content(call(service, "wechat_archive_threads"))["items"] as! [[String: Any]]
        let history = content(call(service, "wechat_archive_history", ["threadId": threads[0]["id"]!]))
        let archiveID = ((history["items"] as! [[String: Any]])[0]["record"] as! [String: Any])["id"] as! String

        let batch = call(service, "wechat_media_lookup", ["messageIds": [photoID, archiveID, fileID, unknown]])
        let summary = content(batch)
        let listed = summary["items"] as! [[String: Any]]
        precondition(blocks(batch).count == 1 && summary["coverage"] as? String == "cache_only")
        precondition(listed.compactMap { $0["messageId"] as? String } == [photoID, archiveID, fileID, unknown])
        precondition((listed[0]["media"] as? [String: Any])?["state"] as? String == "offered")
        precondition((listed[2]["media"] as? [String: Any])?["state"] as? String == "ready")
        precondition(listed[1]["media"] == nil && listed[3]["media"] == nil &&
                     listed[1]["error"] as? String == "unavailable" && listed[3]["error"] as? String == "unavailable")
        precondition(!String(describing: summary).contains(evidence.base64EncodedString()))
        let archived = content(call(service, "wechat_archive_media_lookup", ["messageIds": [fileID, archiveID]]))
        let archRows = archived["items"] as! [[String: Any]]
        precondition(archived["scope"] as? String == "account_archive" &&
                     archRows[0]["error"] as? String == "unavailable" && archRows[1]["media"] != nil)
        let noArchive = LocalMCPService(store: store, threads: [peer], summaries: nil, permitted: { true })!
        precondition(call(noArchive, "wechat_archive_media_lookup", ["messageIds": [archiveID]])["isError"] as? Bool == true)
        let forty = (1...40).map { _ in UUID().uuidString }
        let maximum = content(call(service, "wechat_media_lookup", ["messageIds": forty]))
        precondition((maximum["items"] as? [[String: Any]])?.count == forty.count)
        for bad in [[], ["101"], [fileID, fileID.uppercased()], forty + [unknown]] as [[String]] {
            precondition(call(service, "wechat_media_lookup", ["messageIds": bad])["isError"] as? Bool == true)
        }
        for extra in ["includeBytes", "download", "transferId"] {
            precondition(call(service, "wechat_media_lookup", ["messageIds": [fileID], extra: true])["isError"] as? Bool == true)
        }
        precondition(byteReads == 0 && store.unreadCount == unread && disk.bytes == persisted)
        let registry = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": [:]
        ]))
        let catalog = (try! JSONSerialization.jsonObject(with: registry.body) as! [String: Any])["result"] as! [String: Any]
        let tools = catalog["tools"] as! [[String: Any]]
        let lookup = tools.first { $0["name"] as? String == "wechat_media_lookup" }!
        let schema = lookup["inputSchema"] as! [String: Any]
        let properties = schema["properties"] as! [String: Any]
        precondition((properties["messageIds"] as? [String: Any])?["maxItems"] as? Int == 40 &&
                     properties["download"] == nil && tools.contains { $0["name"] as? String == "wechat_archive_media_lookup" })

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [file.key])
        }
        let afterRecall = content(call(service, "wechat_media_lookup", ["messageIds": [fileID]]))
        let item = (afterRecall["items"] as! [[String: Any]])[0]["media"] as! [String: Any]
        precondition(item["state"] as? String == "recalled" && (item["copies"] as? [[String: Any]])?.isEmpty == true)
        revokeWhileObserving = true
        let revoked = call(service, "wechat_media_lookup", ["messageIds": [photoID, fileID]])
        precondition(revoked["isError"] as? Bool == true && byteReads == 0)
        print("Batch media lookup checks passed: order, limits, isolated scopes, cache-only results, recall and mid-call revocation.")
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> [String: Any] {
        var fields = args
        fields["accountId"] = "iphone"
        let response = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": name, "arguments": fields],
        ]))
        precondition(response.status == 200)
        let object = try! JSONSerialization.jsonObject(with: response.body) as! [String: Any]
        return object["result"] as! [String: Any]
    }

    private static func blocks(_ result: [String: Any]) -> [[String: Any]] { result["content"] as! [[String: Any]] }

    private static func content(_ result: [String: Any]) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data((blocks(result)[0]["text"] as! String).utf8)) as! [String: Any]
    }

    private static func messageIDs(_ service: LocalMCPService) -> [String: String] {
        let threads = content(call(service, "wechat_threads"))["items"] as! [[String: Any]]
        let events = content(call(service, "wechat_messages", ["threadId": threads[0]["id"]!]))["items"] as! [[String: Any]]
        let messages = events.map { $0["record"] as! [String: Any] }
        return Dictionary(uniqueKeysWithValues: messages.map { ($0["kind"] as! String, $0["id"] as! String) })
    }
}
