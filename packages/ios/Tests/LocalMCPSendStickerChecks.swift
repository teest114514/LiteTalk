import Foundation

private final class StickerSendDisk: InboxPersistence {
    var bytes: Data?
    var deniesWrite = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !deniesWrite else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct TestStickerDriver: StickerSubmissionDriver {
    let account: String
    let submit: (StickerSubmission) -> TextSubmissionOutcome
    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome { submit(intent) }
}

@main
@MainActor
private enum LocalMCPSendStickerChecks {
    static func main() async throws {
        let disk = StickerSendDisk()
        let account = "fixture_self", peer = "fixture_recipient", other = "fixture_other", excluded = "fixture_outside"
        let gif = try OutgoingSticker.builtin(0)
        let different = String(repeating: "1", count: 32)
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [peer, other, excluded].enumerated().map { index, thread in
                .init(id: String(10 + index), threadID: thread, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            }, deferred: [])
        }
        let shelf = LocalMCPSavedStickers(permitted: { true })
        let queue = LocalMCPRequests(permitted: { true })
        let readOnly = LocalMCPService(store: store, threads: [peer, other], summaries: nil, savedStickers: shelf, permitted: { true })!
        let noShelf = LocalMCPService(store: store, threads: [peer, other], summaries: nil, requests: queue, permitted: { true })!
        let grant = LocalMCPService(store: store, threads: [peer, other], summaries: nil, requests: queue,
                                    savedStickers: shelf, archiveThreads: [excluded], permitted: { true })!
        precondition(tools(grant).contains("wechat_send_sticker") && !tools(readOnly).contains("wechat_send_sticker") &&
                     !tools(noShelf).contains("wechat_send_sticker") && !shelf.allowBytes)
        let tokens = threadIDs(grant)
        let recipient = tokens[peer]!, otherThread = tokens[other]!
        let outside = items(call(grant, "wechat_archive_threads")!)[0]["id"] as! String
        shelf.install(try saved([gif.id, different]))
        let sticker = stickerIDs(grant)[0]
        let differentSticker = stickerIDs(grant)[1]
        let base: [String: Any] = ["threadId": recipient, "stickerId": sticker, "idempotencyKey": "fixture-send"]
        func propose(_ options: [String: Any] = [:]) -> [String: Any]? {
            call(grant, "wechat_send_sticker", base.merging(options) { _, new in new })
        }
        let initialBytes = disk.bytes
        precondition(call(readOnly, "wechat_send_sticker", base) == nil)
        for options in [["threadId": outside], ["stickerId": gif.id], ["stickerId": UUID().uuidString],
                        ["preparationId": UUID().uuidString], ["url": "https://example.invalid/sticker.gif"]] {
            precondition(propose(options) == nil && queue.current == nil)
        }
        let pending = propose()!
        let id = UUID(uuidString: pending["requestId"] as! String)!
        precondition(pending["status"] as? String == "awaiting_confirmation" && disk.bytes == initialBytes)
        precondition(propose()?["requestId"] as? String == id.uuidString && propose(["stickerId": differentSticker]) == nil)
        guard let entry = queue.begin(id), case .sendSticker(let selection) = entry.payload
        else { preconditionFailure("Expected phone approval") }
        precondition(selection.digest == gif.id && selection.recipient == peer && shelf.permitsSend(selection))
        precondition(selection.operation != LocalMCPRequests.operation(account: account, key: "fixture-send", kind: .sticker))
        var sends = 0
        let driver = TestStickerDriver(account: account) { intent in
            precondition(intent.sticker.original == gif.original && intent.confirmedRecipient == peer && queue.owns(id))
            precondition(store.ownsMCPSticker(intent, operation: selection.operation, to: peer, digest: gif.id))
            precondition(!store.ownsMCPSticker(intent, operation: selection.operation, to: other, digest: gif.id))
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(saved.messages.contains { $0.delivery?.phase == .submitting &&
                $0.delivery?.mcpStickerDigest == gif.id && $0.attachedSticker?.protectedPacket == nil })
            sends += 1
            return .accepted("67")
        }
        let sendAllowed = { queue.owns(id) && shelf.permitsSend(selection) }
        disk.deniesWrite = true
        let denied = await store.submitMCPSticker(gif, operation: selection.operation, to: peer, permitted: sendAllowed, using: driver)
        precondition(denied == nil && sends == 0)
        disk.deniesWrite = false
        let delivered = await store.submitMCPSticker(gif, operation: selection.operation, to: peer, permitted: sendAllowed, using: driver)
        queue.finish(id, as: .delivery(delivered))
        precondition(delivered == .accepted && sends == 1)
        precondition(propose()?["existingReceipt"] as? Bool == true)
        precondition(propose(["threadId": otherThread]) == nil && propose(["stickerId": differentSticker]) == nil)
        let rec = call(grant, "wechat_recall", ["requestId": id.uuidString])!
        precondition(rec["status"] as? String == "awaiting_confirmation")
        queue.decline(UUID(uuidString: rec["requestId"] as! String)!)

        let interrupted = propose(["idempotencyKey": "removed-before-send"])!
        let interruptedID = UUID(uuidString: interrupted["requestId"] as! String)!
        guard let entry = queue.begin(interruptedID), case .sendSticker(let removed) = entry.payload
        else { preconditionFailure("Expected second reviewed send") }
        shelf.install(try saved([different]))
        precondition(!shelf.permitsSend(removed) && propose() == nil)
        let changed = await store.submitMCPSticker(gif, operation: removed.operation, to: peer,
            permitted: { queue.owns(interruptedID) && shelf.permitsSend(removed) }, using: driver)
        precondition(changed == nil && sends == 1)
        queue.finish(interruptedID, as: .delivery(changed))

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [],
                  recalls: [.init(threadID: peer, serverOrLocalID: "67")])
        }
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let freshShelf = LocalMCPSavedStickers(permitted: { true })
        freshShelf.install(try saved([gif.id]))
        let freshQueue = LocalMCPRequests(permitted: { true })
        let freshGrant = LocalMCPService(store: reopened, threads: [peer], summaries: nil, requests: freshQueue,
                                         savedStickers: freshShelf, permitted: { true })!
        let freshThread = threadIDs(freshGrant)[peer]!
        let freshSticker = stickerIDs(freshGrant)[0]
        precondition(freshThread != recipient && freshSticker != sticker)
        precondition(reopened.snapshot.messages.first(where: { $0.delivery?.operation == selection.operation })?.attachedSticker == nil)
        let recovered = call(freshGrant, "wechat_send_sticker",
                             ["threadId": freshThread, "stickerId": freshSticker, "idempotencyKey": "fixture-send"])
        precondition(recovered?["status"] as? String == "service_accepted" && recovered?["existingReceipt"] as? Bool == true)
        let repeated = await reopened.submitMCPSticker(gif, operation: selection.operation, to: peer, permitted: { true }, using: driver)
        precondition(repeated == .accepted && freshQueue.current == nil && sends == 1)
        print("LocalMCPSendStickerChecks: scoped Saved selector, local approval, stale selection, atomic send receipt and no replay after reopen/recall passed")
    }

    private static func saved(_ ids: [String]) throws -> StickerLibraryResult {
        try JSONDecoder().decode(StickerLibraryResult.self, from: JSONSerialization.data(withJSONObject: ["saved": ids]))
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func stickerIDs(_ grant: LocalMCPService) -> [String] {
        items(call(grant, "wechat_stickers", ["action": "list"])!).map { $0["id"] as! String }
    }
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
