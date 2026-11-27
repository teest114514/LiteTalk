import Foundation

private final class SyncReplayDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPSyncReplayChecks {
    static func main() async throws {
        let account = "fixture_self", chosen = "selected_peer", other = "nongranted_peer", room = "fixture@chatroom"
        let body = "fixture content not carried by events"
        let old = ChatMessage(id: "11", threadID: chosen, body: body, outgoing: false, timestamp: 1)
        let privateRow = ChatMessage(id: "12", threadID: other, body: body, outgoing: false, timestamp: 2)
        let groupRow = ChatMessage(id: "13", threadID: room, body: body, outgoing: false, timestamp: 3)
        let disk = SyncReplayDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [old, privateRow, groupRow], deferred: [])
        }
        let initialBytes = disk.bytes
        let unread = store.unreadCount
        let selected: Set<String> = [chosen, room]
        let archive: Set<String> = selected.union([other])
        var permitted = true
        let grant = LocalMCPService(store: store, threads: selected, summaries: nil,
                                    includeSyncEvents: true, archiveThreads: archive, permitted: { permitted })!
        let disabled = LocalMCPService(store: store, threads: selected, summaries: nil, permitted: { true })!
        let archiveOnly = LocalMCPService(store: store, threads: [], summaries: nil,
                                          includeSyncEvents: true, archiveThreads: archive, permitted: { true })!
        precondition(tools(grant).contains("wechat_events"))
        for denied in [disabled, archiveOnly] {
            precondition(!tools(denied).contains("wechat_events"))
            precondition(call(denied, "wechat_events") == nil)
        }
        precondition(call(grant, "wechat_events", ["newest": 1]) == nil)
        precondition(call(grant, "wechat_events", ["limit": 31]) == nil)
        let first = call(grant, "wechat_events", ["limit": 1])!
        let firstCursor = first["nextCursor"] as! String
        let firstItem = items(first)[0]
        precondition(items(first).count == 1 && first["hasMore"] as? Bool == true)
        precondition(firstItem["kind"] as? String == "message.committed")
        let threadID = firstItem["threadId"] as! String
        let messageID = firstItem["messageId"] as! String
        let threads = items(call(grant, "wechat_threads")!)
        precondition(threads.contains { $0["id"] as? String == threadID && $0["title"] as? String == chosen })
        precondition(call(grant, "wechat_message", ["messageId": messageID]) != nil)
        let next = call(grant, "wechat_events", ["after": firstCursor])!
        precondition(items(next).count == 1 && next["hasMore"] as? Bool == false)
        precondition(items(next)[0]["threadId"] as? String != threadID)
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: [first, next]), as: UTF8.self)
        for hidden in [chosen, other, room, account, body] { precondition(!serialized.contains(hidden)) }
        precondition(call(grant, "wechat_events", ["after": firstCursor, "newest": true]) == nil)
        let corrupted = (firstCursor.hasPrefix("A") ? "B" : "A") + firstCursor.dropFirst()
        precondition(call(grant, "wechat_events", ["after": corrupted])?["status"] as? String == "cursor_invalid")
        let head = call(grant, "wechat_events", ["newest": true])!
        precondition(items(head).isEmpty && head["hasMore"] as? Bool == false)
        let saved = head["nextCursor"] as! String
        precondition(store.unreadCount == unread && store.snapshot.syncJournal?.bookmark == 0 && disk.bytes == initialBytes)

        var update = groupRow
        update.groupSenderID = "fixture_member"
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [update], deferred: [], recalls: [old.key])
        }
        precondition(store.snapshot.syncJournal?.events.last?.thread == chosen)
        precondition(store.isRecalled(old.key))

        // Include scoped group changes and legacy unscoped records from
        // the persisted format. None of these records is a remote command.
        var fixture = store.snapshot
        fixture.recordSyncActivity([.init(kind: .groupUpdated, thread: room), .init(kind: .groupUpdated),
                                    .init(kind: .messageRecalled, thread: other), .init(kind: .messageRecalled)])
        try disk.save(JSONEncoder().encode(fixture))
        permitted = false
        precondition(call(grant, "wechat_events", ["after": saved]) == nil)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let regrant = LocalMCPService(store: reopened, threads: selected, summaries: nil,
                                      includeSyncEvents: true, permitted: { true })!
        let resumed = call(regrant, "wechat_events", ["after": saved])!
        let changes = items(resumed)
        precondition(changes.compactMap { $0["kind"] as? String } == ["message.updated", "message.recalled", "group.updated"])
        precondition(changes[1]["messageId"] == nil && changes[2]["messageId"] == nil)
        precondition(changes[1]["threadId"] as? String != threadID)
        precondition(call(regrant, "wechat_message", ["messageId": messageID]) == nil)
        let updatedID = changes[0]["messageId"] as! String
        precondition(call(regrant, "wechat_message", ["messageId": updatedID]) != nil)
        let afterReplay = resumed["nextCursor"] as! String
        precondition(items(call(regrant, "wechat_events", ["after": afterReplay])!).isEmpty)
        let broader = LocalMCPService(store: reopened, threads: archive, summaries: nil,
                                      includeSyncEvents: true, permitted: { true })!
        precondition(call(broader, "wechat_events", ["after": saved])?["status"] as? String == "cursor_invalid")

        fixture.recordSyncActivity(Array(repeating: .init(kind: .contactUpdated), count: LocalSyncJournal.capacity + 1))
        try disk.save(JSONEncoder().encode(fixture))
        let pruned = DemoStore(liveAccount: account, disk: disk)
        let retention = LocalMCPService(store: pruned, threads: selected, summaries: nil,
                                        includeSyncEvents: true, permitted: { true })!
        let expired = call(retention, "wechat_events", ["after": afterReplay])!
        precondition(expired["status"] as? String == "cursor_expired" && items(expired).isEmpty && expired["nextCursor"] == nil)
        let recovered = call(retention, "wechat_events", ["newest": true])!
        precondition(recovered["status"] as? String == "ready" && recovered["nextCursor"] is String)
        precondition(pruned.snapshot.syncJournal?.bookmark == 0)
        print("LocalMCPSyncReplayChecks: opt-in, exact scope, retained replay across reopen, recall privacy, expired/tampered cursors and read-only state passed")
    }

    private static func items(_ value: [String: Any]) -> [[String: Any]] { value["items"] as! [[String: Any]] }

    private static func tools(_ grant: LocalMCPService) -> [String] {
        let result = response(grant, method: "tools/list", params: [:])
        return (result?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    private static func call(_ grant: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> [String: Any]? {
        let result = response(grant, method: "tools/call", params: ["name": name,
            "arguments": args.merging(["accountId": "iphone"]) { value, _ in value }])
        guard result?["isError"] as? Bool != true,
              let content = result?["content"] as? [[String: Any]], let text = content.first?["text"] as? String
        else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private static func response(_ grant: LocalMCPService, method: String, params: [String: Any]) -> [String: Any]? {
        let payload = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let reply = grant.respond(to: payload)
        guard reply.status == 200, let envelope = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
