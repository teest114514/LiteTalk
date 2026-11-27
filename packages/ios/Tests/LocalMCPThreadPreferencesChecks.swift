import Foundation

private final class MCPPreferenceDisk: InboxPersistence {
    var bytes: Data?
    var reject = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !reject else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPPreferenceDriver: ThreadPreferenceDriver {
    let account: String
    let submit: (ThreadPreferenceAttempt) -> ThreadPreferenceResult
    func submitThreadPreference(_ attempt: ThreadPreferenceAttempt) async -> ThreadPreferenceResult { submit(attempt) }
}

@main
@MainActor
private enum LocalMCPThreadPreferencesChecks {
    static func main() async throws {
        let disk = MCPPreferenceDisk()
        let account = "fixture_self", peer = "fixture_peer", room = "fixture@chatroom", archive = "archive_only"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [peer, room, archive].enumerated().map {
                .init(id: String(100 + $0.offset), threadID: $0.element, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            }, deferred: [])
        }
        func prefs(_ thread: String, _ stamp: Character, pinned: Bool, muted: Bool, folded: Bool? = nil) -> ThreadPreferences {
            .init(thread: thread, version: String(repeating: stamp, count: 64), pinned: pinned, muted: muted,
                  groupFolded: folded, canPin: true, canMute: true)
        }
        let direct = prefs(peer, "a", pinned: false, muted: false)
        let folded = prefs(room, "b", pinned: false, muted: true, folded: true)
        precondition(store.rememberThreadPreferences(direct, requested: peer))
        precondition(store.rememberThreadPreferences(folded, requested: room))
        let initial = disk.bytes
        let queue = LocalMCPRequests(permitted: { true })
        let grant = LocalMCPService(store: store, threads: [peer, room], summaries: nil, requests: queue,
                                    includeThreadPreferences: true, archiveThreads: [archive], permitted: { true })!
        let off = LocalMCPService(store: store, threads: [peer, room], summaries: nil, requests: queue, permitted: { true })!
        let readOnly = LocalMCPService(store: store, threads: [peer, room], summaries: nil,
                                       includeThreadPreferences: true, permitted: { true })!
        let tool = "wechat_thread_preferences"
        precondition(tools(grant).contains(tool) && !tools(off).contains(tool) && !tools(readOnly).contains(tool))
        let tokens = threads(grant)
        let peerID = tokens[peer]!, groupID = tokens[room]!
        let archiveID = items(call(grant, "wechat_archive_threads")!)[0]["id"] as! String
        let cache = call(grant, tool, ["action": "status", "threadId": groupID])!
        precondition(cache["status"] as? String == "cached" && cache["groupFolded"] as? Bool == true &&
                     cache["pinned"] as? Bool == false && cache["version"] == nil && disk.bytes == initial)
        for denied in [off, readOnly] {
            precondition(call(denied, tool, ["action": "status", "threadId": threads(denied)[peer]!]) == nil)
        }
        let args: [String: Any] = ["action": "request", "threadId": groupID, "kind": "pin", "value": true, "idempotencyKey": "pin-1"]
        func request(_ changes: [String: Any] = [:]) -> [String: Any]? {
            call(grant, tool, args.merging(changes) { _, new in new })
        }
        for invalid: [String: Any] in [
            ["threadId": archiveID], ["threadId": room], ["kind": "fold"], ["value": 1], ["version": folded.version]
        ] {
            precondition(request(invalid) == nil && queue.current == nil)
        }
        let staged = request()!
        let id = UUID(uuidString: staged["requestId"] as! String)!
        precondition(staged["status"] as? String == "awaiting_confirmation" && disk.bytes == initial)
        precondition(request()?["requestId"] as? String == id.uuidString &&
                     request(["threadId": peerID]) == nil && request(["value": false]) == nil)

        let driver = MCPPreferenceDriver(account: account) { _ in preconditionFailure("Unexpected mutation") }
        precondition(queue.begin(id, expecting: .reviewPreference) == nil)
        let unapproved = await store.changeThreadPreference(.pin, to: true, from: folded, permitted: { queue.owns(id) }, using: driver)
        precondition(unapproved.status == .notSubmitted && disk.bytes == initial)
        precondition(queue.begin(id) != nil)
        queue.finishPreferenceCheck(id, observed: folded, own: account, unresolved: false)
        precondition(queue.status(id)?.phase == .reviewPreference && queue.status(id)?.preferenceBaseline == folded)
        precondition(!queue.owns(id) && disk.bytes == initial)
        precondition(call(grant, "xiaomei_request_status", ["requestId": id.uuidString])?["status"] as? String ==
                     "awaiting_preference_confirmation")
        precondition(queue.begin(id, expecting: .reviewPreference) != nil)
        let moved = prefs(room, "c", pinned: false, muted: false, folded: false)
        precondition(store.rememberThreadPreferences(moved, requested: room))
        let stale = await store.changeThreadPreference(.pin, to: true, from: folded, permitted: { queue.owns(id) }, using: driver)
        precondition(stale.status == .notSubmitted)
        queue.finish(id, as: .threadPreference(stale.status))

        precondition(store.rememberThreadPreferences(folded, requested: room))
        let second = request(["idempotencyKey": "pin-2"])!
        let secondID = UUID(uuidString: second["requestId"] as! String)!
        precondition(queue.begin(secondID) != nil)
        queue.finishPreferenceCheck(secondID, observed: folded, own: account, unresolved: false)
        precondition(queue.begin(secondID, expecting: .reviewPreference) != nil)
        var mutations = 0
        let uncertain = MCPPreferenceDriver(account: account) { attempt in
            mutations += 1
            precondition(attempt.expectedVersion == folded.version && attempt.kind == .pin && attempt.value &&
                         attempt.requireUnfold && store.ownsThreadPreference(attempt))
            let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(snapshot.threadPreferenceAttempts == [attempt])
            return .init(.needsReview, operation: attempt.operation)
        }
        disk.reject = true
        let blocked = await store.changeThreadPreference(.pin, to: true, from: folded,
                                                          permitted: { queue.owns(secondID) }, using: uncertain)
        disk.reject = false
        precondition(blocked.status == .notSubmitted && mutations == 0)
        let result = await store.changeThreadPreference(.pin, to: true, from: folded,
                                                         permitted: { queue.owns(secondID) }, using: uncertain)
        queue.finish(secondID, as: .threadPreference(result.status))
        precondition(result.status == .needsReview && mutations == 1 && !store.isPinned(room))

        let reloaded = DemoStore(liveAccount: account, disk: disk)
        let secondQueue = LocalMCPRequests(permitted: { true })
        let retry = LocalMCPService(store: reloaded, threads: [room], summaries: nil, requests: secondQueue,
                                    includeThreadPreferences: true, permitted: { true })!
        let newToken = threads(retry)[room]!
        let retryArgs = args.merging(["threadId": newToken]) { _, new in new }
        let after = call(retry, tool, retryArgs)!
        let afterID = UUID(uuidString: after["requestId"] as! String)!
        precondition(secondQueue.begin(afterID) != nil)
        secondQueue.finishPreferenceCheck(afterID, observed: folded, own: account,
                                          unresolved: reloaded.pendingThreadPreference(room) != nil)
        precondition(secondQueue.status(afterID)?.phase == .uncertain && secondQueue.current == nil)
        let noReplay = await reloaded.changeThreadPreference(.pin, to: true, from: folded, using: driver)
        precondition(noReplay.status == .notSubmitted && mutations == 1)

        let confirmed = prefs(room, "d", pinned: true, muted: true, folded: false)
        precondition(reloaded.rememberThreadPreferences(confirmed, requested: room))
        precondition(reloaded.pendingThreadPreference(room) == nil && reloaded.isPinned(room))
        let settled = call(retry, tool, retryArgs.merging(["idempotencyKey": "verify-pin"]) { _, new in new })!
        let settledID = UUID(uuidString: settled["requestId"] as! String)!
        precondition(secondQueue.begin(settledID) != nil)
        secondQueue.finishPreferenceCheck(settledID, observed: confirmed, own: account, unresolved: false)
        precondition(secondQueue.status(settledID)?.phase == .preferenceAlreadySet && mutations == 1)

        let unmute = call(retry, tool, retryArgs.merging(["idempotencyKey": "unmute", "kind": "mute", "value": false]) { _, new in new })!
        let unmuteID = UUID(uuidString: unmute["requestId"] as! String)!
        precondition(secondQueue.begin(unmuteID) != nil)
        secondQueue.finishPreferenceCheck(unmuteID, observed: confirmed, own: account, unresolved: false)
        precondition(secondQueue.begin(unmuteID, expecting: .reviewPreference) != nil)
        let unmuted = prefs(room, "e", pinned: true, muted: false, folded: false)
        let muteDriver = MCPPreferenceDriver(account: account) { attempt in
            precondition(attempt.kind == .mute && !attempt.value && !attempt.requireUnfold && reloaded.ownsThreadPreference(attempt))
            return .init(.confirmed, operation: attempt.operation, observed: unmuted)
        }
        let changed = await reloaded.changeThreadPreference(.mute, to: false, from: confirmed,
                                                             permitted: { secondQueue.owns(unmuteID) }, using: muteDriver)
        secondQueue.finish(unmuteID, as: .threadPreference(changed.status))
        precondition(changed.status == .confirmed && !reloaded.isMuted(room) && reloaded.isPinned(room))
        precondition(call(retry, "xiaomei_request_status", ["requestId": unmuteID.uuidString])?["status"] as? String ==
                     "preference_confirmed")
        print("LocalMCPThreadPreferencesChecks: scope, two-stage review, fold validation, atomic write, stale settings and uncertain no-replay passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threads(_ grant: LocalMCPService) -> [String: String] {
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
