import Foundation

private final class MCPTaskDisk: InboxPersistence {
    var bytes: Data?
    var failWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if failWrites { throw CocoaError(.fileWriteUnknown) }
        bytes = data
    }
}

@main
@MainActor
private enum LocalMCPTaskChecks {
    static func main() async throws {
        let account = "fixture_self", peer = "fixture_peer", other = "fixture_other", archive = "archive_only"
        let disk = MCPTaskDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let file = ChatMessage(id: "1101000123456789", threadID: peer, body: "文件", outgoing: false, timestamp: 1_700_000_000,
                               attachedFile: .init(name: "secret-filename.bin", byteCount: 120, protectedPacket: Data([1, 2, 3])))
        let otherFile = ChatMessage(id: "1102", threadID: other, body: "Other fixture", outgoing: false, timestamp: file.timestamp)
        let archived = ChatMessage(id: "1103", threadID: archive, body: "Archive fixture", outgoing: false, timestamp: file.timestamp)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [file, otherFile, archived], deferred: [])
        }
        let body = "Private outgoing fixture"
        let dispatch = store.enqueueText(body, to: peer)!
        let queued = store.enqueueText("Second hidden draft", to: peer)!
        precondition(store.enqueueText("Unrelated", to: other) != nil)
        let serverID = "9007199254741001"
        let driver = KeywordForwardDriver(account: account) { _ in .accepted(serverID) }
        let sent = await store.submitText(dispatch, confirmedRecipient: peer, using: driver)
        precondition(sent)
        let target = LocalDownloadTask.Subject.media(.init(key: file.key, kind: .file))
        let otherTarget = LocalDownloadTask.Subject.media(.init(key: otherFile.key, kind: .file))
        let archivedTarget = LocalDownloadTask.Subject.media(.init(key: archived.key, kind: .file))
        var downloads: [LocalDownloadTask] = [
            .init(id: target, phase: .receiving(40, 120), date: .now),
            .init(id: target, phase: .cached, date: nil),
            .init(id: otherTarget, phase: .verified, date: nil),
            .init(id: archivedTarget, phase: .cached, date: nil),
            .init(id: .stickerPack("private-pack"), phase: .verifying, date: nil)
        ]
        let grant = LocalMCPService(store: store, threads: [peer, other], summaries: nil, includeTasks: true,
                                    downloadTasks: { downloads }, archiveThreads: [archive], permitted: { true })!
        let off = LocalMCPService(store: store, threads: [peer], summaries: nil, permitted: { true })!
        let archiveOnly = LocalMCPService(store: store, threads: [], summaries: nil, includeTasks: true,
                                          downloadTasks: { downloads }, archiveThreads: [archive], permitted: { true })!
        precondition(tools(grant).contains("wechat_tasks") && !tools(off).contains("wechat_tasks") &&
                     !tools(archiveOnly).contains("wechat_tasks"))
        let tokens = threadIDs(grant), peerID = tokens[peer]!, otherID = tokens[other]!
        let archivedID = items(call(grant, "wechat_archive_threads")!)[0]["id"] as! String
        let initial = disk.bytes
        let unread = store.unreadCount
        func jobs(_ kind: String, thread: String? = nil, limit: Int = 30) -> [String: Any]? {
            call(grant, "wechat_tasks", ["action": "list", "kind": kind, "threadId": thread ?? peerID, "limit": limit])
        }
        func task(_ id: String, thread: String? = nil) -> [String: Any]? {
            call(grant, "wechat_tasks", ["action": "get", "taskId": id, "threadId": thread ?? peerID])?["item"] as? [String: Any]
        }
        precondition(jobs("send", thread: archivedID) == nil && jobs("send", limit: 31) == nil &&
                     jobs("unknown") == nil && call(grant, "wechat_tasks", ["action": "cancel", "threadId": peerID]) == nil)
        let outgoing = items(jobs("send")!)
        precondition(outgoing.count == 2 && items(jobs("send", limit: 1)!).count == 1)
        let accepted = outgoing.first { $0["phase"] as? String == "accepted" }!
        let pending = outgoing.first { $0["phase"] as? String == "queued" }!
        let sendID = accepted["taskId"] as! String
        precondition(accepted["projection"] as? String == "awaiting_sync" && accepted["messageId"] == nil)
        precondition(pending["needsAttention"] as? Bool == true && task(queued.serverOrLocalID) == nil)
        precondition(task(sendID, thread: otherID) == nil && task(sendID)?["phase"] as? String == "accepted")
        let idAndTasks = try JSONSerialization.data(withJSONObject: outgoing)
        for privateValue in [peer, dispatch.serverOrLocalID, serverID, body, "Second hidden draft"] {
            precondition(idAndTasks.range(of: Data(privateValue.utf8)) == nil)
        }

        let incoming = items(jobs("download")!)
        precondition(incoming.count == 1 && incoming[0]["receivedBytes"] as? Int == 40 && incoming[0]["totalBytes"] as? Int == 120)
        let downloadID = incoming[0]["taskId"] as! String
        let messageID = incoming[0]["messageId"] as! String
        precondition(call(grant, "wechat_message", ["messageId": messageID]) != nil)
        precondition(task(downloadID, thread: archivedID) == nil && task(downloadID, thread: otherID) == nil)
        let progressJSON = try JSONSerialization.data(withJSONObject: incoming)
        for privateValue in [file.id, "secret-filename.bin", "private-pack", file.body] {
            precondition(progressJSON.range(of: Data(privateValue.utf8)) == nil)
        }
        downloads[0] = .init(id: target, phase: .verified, date: .now)
        precondition(task(downloadID)?["phase"] as? String == "verified" && task(downloadID)?["receivedBytes"] == nil)
        precondition(disk.bytes == initial && unread == store.unreadCount)

        let queue = LocalMCPRequests(permitted: { true })
        let cancellation = LocalMCPService(store: store, threads: [peer, other], summaries: nil, requests: queue,
                                           includeTasks: true, downloadTasks: { downloads }, allowQueuedCancellation: true,
                                           archiveThreads: [archive], permitted: { true })!
        let withoutTasks = LocalMCPService(store: store, threads: [peer], summaries: nil,
                                           requests: LocalMCPRequests(permitted: { true }),
                                           allowQueuedCancellation: true, permitted: { true })!
        let withoutCancellation = LocalMCPService(store: store, threads: [peer], summaries: nil,
                                                  requests: LocalMCPRequests(permitted: { true }),
                                                  includeTasks: true, permitted: { true })!
        let tool = "wechat_cancel_queued_text"
        precondition(tools(cancellation).contains(tool))
        precondition([grant, off, archiveOnly, withoutTasks, withoutCancellation].allSatisfy { !tools($0).contains(tool) })
        let cancelThreads = threadIDs(cancellation), cp = cancelThreads[peer]!, co = cancelThreads[other]!
        let ca = items(call(cancellation, "wechat_archive_threads")!)[0]["id"] as! String
        func cancelTasks(_ kind: String, thread: String? = nil) -> [[String: Any]] {
            items(call(cancellation, "wechat_tasks", ["action": "list", "threadId": thread ?? cp, "kind": kind])!)
        }
        func idForPhase(_ rows: [[String: Any]], _ phase: String) -> String {
            rows.first { $0["phase"] as? String == phase }!["taskId"] as! String
        }
        func request(_ id: String, _ key: String, thread: String? = nil, accountID: String = "iphone") -> [String: Any]? {
            call(cancellation, tool, ["threadId": thread ?? cp, "taskId": id, "idempotencyKey": key, "accountId": accountID])
        }
        func status(_ id: UUID) -> [String: Any]? {
            call(cancellation, "xiaomei_request_status", ["requestId": id.uuidString])
        }
        let cancelPending = idForPhase(cancelTasks("send"), "queued")
        let cancelAccepted = idForPhase(cancelTasks("send"), "accepted")
        let cancelOther = idForPhase(cancelTasks("send", thread: co), "queued")
        let cancelDownload = idForPhase(cancelTasks("download"), "verified")
        for (id, thread) in [(cancelPending, co), (cancelPending, ca), (pending["taskId"] as! String, cp),
                             (queued.serverOrLocalID, cp), (cancelDownload, cp), (cancelAccepted, cp)] {
            precondition(request(id, "scope", thread: thread) == nil)
        }
        precondition(request(cancelPending, "scope", accountID: "fixture_self") == nil)
        precondition(request(cancelPending, "invalid key") == nil)
        precondition(queue.current == nil && disk.bytes == initial)
        let proposal = request(cancelPending, "one")!
        let proposalID = UUID(uuidString: proposal["requestId"] as! String)!
        precondition(proposal["status"] as? String == "awaiting_confirmation" && proposal["submitted"] as? Bool == false)
        precondition(request(cancelPending, "one")?["requestId"] as? String == proposalID.uuidString)
        precondition(request(cancelOther, "one", thread: co) == nil)
        queue.approveQueuedCancellation(proposalID, in: store) { _ in false }
        precondition(disk.bytes == initial && store.queuedTextCancellation(queued, in: peer) != nil)
        queue.approveQueuedCancellation(proposalID, in: store) { $0 == peer }
        let completed = status(proposalID)!
        precondition(completed["status"] as? String == "queued_text_cancelled" &&
                     completed["submitted"] as? Bool == false && completed["retryable"] as? Bool == false)
        precondition(Set(completed.keys) == ["requestId", "status", "submitted", "action", "retryable"])
        precondition(idForPhase(cancelTasks("send"), "cancelled") == cancelPending)
        precondition(request(cancelPending, "one")?["status"] as? String == "queued_text_cancelled" &&
                     request(cancelPending, "new-key") == nil)
        let persisted = DemoStore(liveAccount: account, disk: disk)
        precondition(persisted.localSendTasks(in: peer).first { $0.key == queued }?.phase == .cancelled)

        let failed = UUID(uuidString: request(cancelOther, "storage", thread: co)!["requestId"] as! String)!
        let beforeFailure = disk.bytes
        disk.failWrites = true
        queue.approveQueuedCancellation(failed, in: store) { $0 == other }
        disk.failWrites = false
        precondition(disk.bytes == beforeFailure && idForPhase(cancelTasks("send", thread: co), "queued") == cancelOther)
        precondition(status(failed)?["status"] as? String == "queued_text_storage_unavailable")

        let racing = store.enqueueText("Racing fixture", to: peer)!
        let racingTask = idForPhase(cancelTasks("send"), "queued")
        let racingID = UUID(uuidString: request(racingTask, "race")!["requestId"] as! String)!
        let racingDriver = KeywordForwardDriver(account: account) { _ in
            queue.approveQueuedCancellation(racingID, in: store) { $0 == peer }
            precondition(status(racingID)?["status"] as? String == "queued_text_no_longer_queued")
            return .needsReview
        }
        _ = await store.submitText(racing, confirmedRecipient: peer, using: racingDriver)
        precondition(idForPhase(cancelTasks("send"), "needs_review") == racingTask && request(racingTask, "uncertain") == nil)
        cancellation.stop()
        precondition(status(proposalID) == nil)

        let joined = ChatMessage(id: serverID, threadID: peer, body: body, outgoing: true, timestamp: 1_700_000_100)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [joined], deferred: [], recalls: [file.key])
        }
        let synced = task(sendID)
        precondition(synced?["projection"] as? String == "synced" && synced?["taskId"] as? String == sendID)
        precondition(call(grant, "wechat_message", ["messageId": synced?["messageId"] as! String]) != nil)
        precondition(items(jobs("download")!).isEmpty && task(downloadID) == nil)
        let regrant = LocalMCPService(store: store, threads: [peer], summaries: nil, includeTasks: true,
                                      permitted: { true })!
        let newThread = threadIDs(regrant)[peer]!
        precondition(call(regrant, "wechat_tasks", ["action": "get", "threadId": newThread, "taskId": sendID]) == nil)
        grant.stop()
        precondition(task(sendID) == nil)
        print("LocalMCPTaskChecks: opaque scoped task status and phone-reviewed queued text cancellation passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threadIDs(_ grant: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items(call(grant, "wechat_threads")!).map { ($0["title"] as! String, $0["id"] as! String) })
    }
    private static func tools(_ grant: LocalMCPService) -> Set<String> {
        Set((rpc(grant, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
    }
    private static func call(_ grant: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": name,
            "arguments": args.merging(["accountId": "iphone"]) { a, _ in a }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let body = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let outcome = grant.respond(to: body)
        guard outcome.status == 200, let envelope = try? JSONSerialization.jsonObject(with: outcome.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
