import Foundation

private final class MCPFileDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !denied else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureFileDriver: FileSubmissionDriver {
    let account: String
    let submit: (FileSubmission) -> TextSubmissionOutcome
    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome { submit(intent) }
}

@main
@MainActor
private enum LocalMCPFileSendChecks {
    static func main() async throws {
        let disk = MCPFileDisk(), account = "fixture_self", peer = "fixture_peer", other = "fixture_other", archive = "archive_only"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [peer, other, archive].enumerated().map {
                .init(id: String(10 + $0.offset), threadID: $0.element, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            }, deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true }), uploads = LocalMCPFileUploads(permitted: { true })
        func grant(_ store: DemoStore, _ queue: LocalMCPRequests?, _ uploads: LocalMCPFileUploads?,
                   threads: Set<String>? = nil) -> LocalMCPService {
            LocalMCPService(store: store, threads: threads ?? [peer, other], summaries: nil, requests: queue,
                            fileUploads: uploads, archiveThreads: [archive], permitted: { true })!
        }
        let enabled = grant(store, queue, uploads), disabled = grant(store, queue, nil)
        let archiveOnly = grant(store, queue, uploads, threads: [])
        precondition(tools(enabled).contains("wechat_send_file") && !tools(disabled).contains("wechat_send_file") &&
                     !tools(archiveOnly).contains("wechat_send_file"))
        let tokens = threadIDs(enabled), threadID = tokens[peer]!
        let archiveID = items(call(enabled, "wechat_archive_threads")!)[0]["id"] as! String
        let bytes = Data(repeating: 0x53, count: LocalMCPFileUploads.chunkBytes) + Data([0x54, 0x55, 0x56])
        let digest = MCPFileIdentity.digest(bytes)
        let base: [String: Any] = ["action": "begin", "threadId": threadID, "name": "fixture.bin",
                                   "byteCount": bytes.count, "sha256": digest, "idempotencyKey": "exact-file"]
        func send(_ args: [String: Any]) -> [String: Any]? { call(enabled, "wechat_send_file", args) }
        for bad: [String: Any] in [
            ["threadId": archiveID], ["threadId": peer], ["name": "../escape"], ["byteCount": true],
            ["byteCount": 4 * 1024 * 1024 + 1], ["sha256": "missing"], ["url": "https://example.invalid/"]
        ] { precondition(send(base.merging(bad) { _, new in new }) == nil && uploads.selection == nil) }
        let initial = disk.bytes
        let upload = send(base)!
        let id = upload["uploadId"] as! String
        precondition(send(base)?["uploadId"] as? String == id && upload["nextOffset"] as? Int == 0)
        precondition(send(base.merging(["threadId": tokens[other]!]) { _, new in new }) == nil)
        func chunk(_ start: Int, _ data: Data, for upload: String? = nil) -> [String: Any] {
            ["action": "append", "uploadId": upload ?? id, "offset": start, "data": data.base64EncodedString()]
        }
        func action(_ name: String, _ of: String? = nil) -> [String: Any] { ["action": name, "uploadId": of ?? id] }
        precondition(send(chunk(1, Data([0x20]))) == nil && send(action("send")) == nil)
        let first = Data(bytes.prefix(LocalMCPFileUploads.chunkBytes))
        let encoded = try JSONSerialization.data(withJSONObject: chunk(0, first))
        precondition(encoded.count + 160 < LocalMCPHTTP.bodyCap)
        precondition(send(chunk(0, first))?["nextOffset"] as? Int == first.count)
        precondition(send(chunk(0, first))?["nextOffset"] as? Int == first.count)
        precondition(send(chunk(0, Data([0x20]))) == nil)
        precondition(send(chunk(first.count, Data(bytes.suffix(3))))?["status"] as? String == "upload_complete")
        precondition(disk.bytes == initial && queue.current == nil)
        let proposal = send(action("send"))!
        let request = UUID(uuidString: proposal["requestId"] as! String)!
        precondition(proposal["status"] as? String == "awaiting_confirmation" && disk.bytes == initial)
        precondition(send(action("send"))?["requestId"] as? String == request.uuidString)
        precondition(send(action("discard")) == nil && send(chunk(0, first)) == nil)
        guard case .sendFile(let selection) = queue.status(request)?.payload,
              let file = uploads.file(selection, request: request) else { preconditionFailure("Missing verified upload") }
        precondition(file.bytes == bytes && selection.identity.sha256 == digest && selection.recipient == peer)
        let forbidden = MCPFixtureFileDriver(account: account) { _ in preconditionFailure("Not approved") }
        let unapproved = await store.submitMCPFile(file, identity: selection.identity, operation: selection.operation, to: peer,
                                                    permitted: { queue.owns(request) }, using: forbidden)
        precondition(unapproved == nil && disk.bytes == initial && queue.begin(request) != nil)
        var sent = 0
        let driver = MCPFixtureFileDriver(account: account) { intent in
            sent += 1
            precondition(store.ownsMCPFile(intent, operation: selection.operation, to: peer, identity: selection.identity))
            precondition(intent.file.bytes == bytes && intent.confirmedRecipient == peer)
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(saved.messages.contains { $0.delivery?.phase == .submitting &&
                $0.delivery?.mcpFileFingerprint == selection.identity.fingerprint && $0.attachedFile?.protectedPacket == nil })
            return .needsReview
        }
        let allowed = { queue.owns(request) && uploads.permitsSend(selection, request: request) }
        disk.denied = true
        let blocked = await store.submitMCPFile(file, identity: selection.identity, operation: selection.operation, to: peer,
                                                permitted: allowed, using: driver)
        disk.denied = false
        precondition(blocked == nil && sent == 0)
        let changed = try OutgoingFile(name: file.name, bytes: Data(repeating: 0x54, count: bytes.count))
        let tampered = await store.submitMCPFile(changed, identity: selection.identity, operation: selection.operation, to: peer,
                                                 permitted: allowed, using: driver)
        precondition(tampered == nil && sent == 0)
        let result = await store.submitMCPFile(file, identity: selection.identity, operation: selection.operation, to: peer,
                                               permitted: allowed, using: driver)
        queue.finish(request, as: .delivery(result))
        precondition(result == .needsReview && sent == 1)
        precondition(send(action("status")) == nil && uploads.received == 0)

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let resumed = grant(reopened, LocalMCPRequests(permitted: { true }), LocalMCPFileUploads(permitted: { true }))
        let renewed = base.merging(["threadId": threadIDs(resumed)[peer]!]) { _, new in new }
        let recovered = call(resumed, "wechat_send_file", renewed)
        precondition(recovered?["status"] as? String == "result_uncertain" && recovered?["existingReceipt"] as? Bool == true)
        precondition(call(resumed, "wechat_send_file", renewed.merging(["name": "changed.bin"]) { _, new in new }) == nil)
        let replay = await reopened.submitMCPFile(file, identity: selection.identity, operation: selection.operation, to: peer,
                                                   permitted: { true }, using: forbidden)
        precondition(replay == .needsReview && sent == 1)

        let second = send(base.merging(["byteCount": 1, "idempotencyKey": "wrong-hash"]) { _, new in new })!["uploadId"] as! String
        precondition(send(chunk(0, Data([0x20]), for: second)) != nil)
        precondition(send(action("send", second)) == nil && uploads.selection == nil && uploads.received == 0)
        let third = send(base.merging(["idempotencyKey": "discard"]) { _, new in new })!["uploadId"] as! String
        precondition(send(action("discard", third))?["status"] as? String == "discarded")
        let fourth = send(base.merging(["idempotencyKey": "revoke"]) { _, new in new })!["uploadId"] as! String
        precondition(send(chunk(0, Data([0x20]), for: fourth)) != nil)
        enabled.stop()
        precondition(!uploads.isAuthorized && uploads.received == 0 && uploads.selection == nil)
        print("LocalMCPFileSendChecks: grant binding, bounded offsets, exact SHA-256, phone approval, protected receipt and no uncertain replay passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threadIDs(_ grant: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items(call(grant, "wechat_threads")!).map { ($0["title"] as! String, $0["id"] as! String) })
    }
    private static func tools(_ grant: LocalMCPService) -> [String] {
        (rpc(grant, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    private static func call(_ grant: LocalMCPService, _ name: String, _ args: [String: Any] = [:]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": name, "arguments": args.merging(["accountId": "iphone"]) { a, _ in a }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let input = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let outcome = grant.respond(to: input)
        guard outcome.status == 200, let envelope = try? JSONSerialization.jsonObject(with: outcome.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
