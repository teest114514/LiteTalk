import Foundation

private final class MCPReadDisk: InboxPersistence {
    var bytes: Data?
    var writeDenied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !writeDenied else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureReadDriver: ConversationReadDriver {
    let account: String
    let submit: (ConversationReadAttempt) -> ConversationReadResult
    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult { submit(attempt) }
}

@main
@MainActor
private enum LocalMCPReadChecks {
    static func main() async throws {
        let account = "fixture_self", peer = "fixture_peer", other = "other_peer", excluded = "archive_only"
        let disk = MCPReadDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        func msg(_ id: String, _ thread: String, _ stamp: Double) -> ChatMessage {
            .init(id: id, threadID: thread, body: "Fixture", outgoing: false, timestamp: stamp)
        }
        let original = msg("9007199254741001", peer, 200)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original, msg("20", other, 202), msg("30", excluded, 203)], deferred: [])
        }
        let initial = disk.bytes
        let queue = LocalMCPRequests(permitted: { true })
        let grant = LocalMCPService(store: store, threads: [peer, other], summaries: nil, requests: queue,
                                    includeReadUpdates: true, archiveThreads: [excluded], permitted: { true })!
        let off = LocalMCPService(store: store, threads: [peer, other], summaries: nil, requests: queue, permitted: { true })!
        let readonly = LocalMCPService(store: store, threads: [peer, other], summaries: nil,
                                       includeReadUpdates: true, permitted: { true })!
        precondition(tools(grant).contains("wechat_mark_read") && !tools(off).contains("wechat_mark_read") &&
                     !tools(readonly).contains("wechat_mark_read"))
        let threads = threadIDs(grant)
        let peerID = threads[peer]!, otherID = threads[other]!
        let archiveID = items(call(grant, "wechat_archive_threads")!)[0]["id"] as! String
        let status = call(grant, "wechat_mark_read", ["action": "status", "threadId": peerID])!
        let firstToken = status["boundaryId"] as! String
        precondition(status["localUnread"] as? Int == 1 && status["throughTime"] as? Int == 200)
        let encodedStatus = try JSONSerialization.data(withJSONObject: status)
        precondition(encodedStatus.range(of: Data(original.id.utf8)) == nil)
        precondition(call(grant, "wechat_mark_read", ["action": "status", "threadId": archiveID]) == nil)
        for denied in [off, readonly] {
            precondition(call(denied, "wechat_mark_read", ["action": "status", "threadId": threadIDs(denied)[peer]!]) == nil)
        }
        func request(_ token: String, _ thread: String) -> [String: Any]? {
            call(grant, "wechat_mark_read", ["action": "request", "threadId": thread, "boundaryId": token])
        }
        precondition(request(firstToken, otherID) == nil && request(original.id, peerID) == nil && queue.current == nil)
        precondition(call(grant, "wechat_history", ["threadId": peerID]) != nil && disk.bytes == initial)
        let pending = request(firstToken, peerID)!
        let staleID = UUID(uuidString: pending["requestId"] as! String)!
        precondition(pending["status"] as? String == "awaiting_confirmation" &&
                     request(firstToken, peerID)?["requestId"] as? String == staleID.uuidString &&
                     disk.bytes == initial && store.unread(in: peer) == 1)
        guard case .conversationRead(let frozen) = queue.begin(staleID)?.payload
        else { preconditionFailure("Expected approved read request") }
        precondition(frozen.serverID == original.id)

        // A new row in the same second changes the exact boundary too.
        let newer = msg("2", peer, 200)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [newer], deferred: [])
        }
        let untouched = disk.bytes
        let driver = MCPFixtureReadDriver(account: account) { _ in preconditionFailure("Stale or unauthorized handoff") }
        let stale = await store.syncConversationRead(frozen, confirmedThread: peer, permitted: { queue.owns(staleID) }, using: driver)
        queue.finish(staleID, as: .conversationRead(stale))
        precondition(stale == .notSubmitted && disk.bytes == untouched && store.unread(in: peer) == 2)
        precondition(request(firstToken, peerID) == nil)
        let fresh = call(grant, "wechat_mark_read", ["action": "status", "threadId": peerID])!
        let freshToken = fresh["boundaryId"] as! String
        precondition(freshToken != firstToken && fresh["throughTime"] as? Int == 200)
        let proposal = request(freshToken, peerID)!
        let id = UUID(uuidString: proposal["requestId"] as! String)!
        let newBoundary = store.conversationReadBoundary(peer)!
        let unapproved = await store.syncConversationRead(newBoundary, confirmedThread: peer, permitted: { queue.owns(id) }, using: driver)
        precondition(unapproved == .notSubmitted && disk.bytes == untouched)
        guard case .conversationRead(let approved) = queue.begin(id)?.payload
        else { preconditionFailure("Expected second approval") }
        precondition(approved == newBoundary && approved.serverID == newer.id)
        var sends = 0
        let uncertainDriver = MCPFixtureReadDriver(account: account) { attempt in
            sends += 1
            precondition(attempt.boundary == approved && store.ownsConversationRead(attempt))
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(saved.readAttempts?[peer] == attempt && saved.readCutoffs?[peer] == 200)
            return .init(.needsReview, operation: attempt.operation, boundary: attempt.boundary)
        }
        disk.writeDenied = true
        let blocked = await store.syncConversationRead(approved, confirmedThread: peer,
                                                       permitted: { queue.owns(id) }, using: uncertainDriver)
        disk.writeDenied = false
        precondition(blocked == .notSubmitted && sends == 0 && disk.bytes == untouched)
        let uncertain = await store.syncConversationRead(approved, confirmedThread: peer,
                                                         permitted: { queue.owns(id) }, using: uncertainDriver)
        queue.finish(id, as: .conversationRead(uncertain))
        precondition(uncertain == .needsReview && sends == 1 && store.unread(in: peer) == 0 &&
                     store.unread(in: other) == 1 && store.unread(in: excluded) == 1)
        let review = call(grant, "xiaomei_request_status", ["requestId": id.uuidString])
        precondition(review?["status"] as? String == "result_uncertain" && review?["retryable"] as? Bool == false)

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let reopenedQueue = LocalMCPRequests(permitted: { true })
        let newGrant = LocalMCPService(store: reopened, threads: [peer], summaries: nil, requests: reopenedQueue,
                                       includeReadUpdates: true, permitted: { true })!
        let newPeerID = threadIDs(newGrant)[peer]!
        precondition(call(newGrant, "wechat_mark_read", ["action": "request", "threadId": newPeerID, "boundaryId": freshToken]) == nil)
        let restored = call(newGrant, "wechat_mark_read", ["action": "status", "threadId": newPeerID])!
        let prior = call(newGrant, "wechat_mark_read", ["action": "request", "threadId": newPeerID,
                                                       "boundaryId": restored["boundaryId"] as! String])
        precondition(prior?["existingReceipt"] as? Bool == true && prior?["status"] as? String == "result_uncertain")
        precondition(reopenedQueue.current == nil)
        let replay = await reopened.syncConversationRead(approved, confirmedThread: peer, using: driver)
        precondition(replay == .needsReview && sends == 1)

        newGrant.stop()
        precondition(call(newGrant, "wechat_mark_read", ["action": "status", "threadId": newPeerID]) == nil)
        print("LocalMCPReadChecks: opt-in, exact scope, same-second invalidation, protected local cutoff and uncertain no-replay passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threadIDs(_ grant: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items(call(grant, "wechat_threads")!).map { ($0["title"] as! String, $0["id"] as! String) })
    }
    private static func tools(_ grant: LocalMCPService) -> [String] {
        (rpc(grant, "tools/list")?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    private static func call(_ grant: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": name,
            "arguments": args.merging(["accountId": "iphone"]) { value, _ in value }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        let rpc = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = grant.respond(to: rpc)
        guard answer.status == 200, let envelope = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
