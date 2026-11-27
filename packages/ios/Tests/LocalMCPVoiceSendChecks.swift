import Foundation

private final class MCPVoiceSendDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !denied else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureVoiceSendDriver: VoiceSubmissionDriver {
    let account: String
    let submit: (VoiceSubmission) -> TextSubmissionOutcome
    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome { submit(intent) }
}

@main
@MainActor
private enum LocalMCPVoiceSendChecks {
    static func main() async throws {
        let samples = OutgoingVoice.maxSamples + 8_000
        let pcm = Data(repeating: 0, count: samples * 2)
        let bytes = VoiceWave.wrap(pcm)
        let identity = MCPFileIdentity(name: "fixture.wav", count: bytes.count, sha256: MCPFileIdentity.digest(bytes))!
        let file = try OutgoingFile(name: identity.name, bytes: bytes)
        let prepared = try MCPPreparedVoice.prepare(file, identity: identity)
        precondition(prepared.recording.durationMS == 60_500 && prepared.recording.partCount == 2 &&
                     prepared.noteDigests.count == 2 && VoiceWave.accepts(prepared.recording.wav))
        let bad = try OutgoingFile(name: file.name, bytes: Data([1, 2, 3, 4]))
        precondition((try? MCPPreparedVoice.prepare(bad, identity: identity)) == nil)

        let account = "fixture_self", recipient = "fixture_recipient", other = "fixture_other", archived = "archived_only"
        let disk = MCPVoiceSendDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [recipient, other, archived].enumerated().map {
                .init(id: String($0.offset + 10), threadID: $0.element, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            }, deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true }), uploads = LocalMCPFileUploads(permitted: { true })
        func grant(_ store: DemoStore, _ requests: LocalMCPRequests?, allowVoice: Bool) -> LocalMCPService {
            LocalMCPService(store: store, threads: [recipient, other], summaries: nil, requests: requests,
                            fileUploads: uploads, allowVoiceUploads: allowVoice, archiveThreads: [archived], permitted: { true })!
        }
        let enabled = grant(store, queue, allowVoice: true), disabled = grant(store, queue, allowVoice: false)
        let readOnly = grant(store, nil, allowVoice: true)
        let tool = "wechat_send_voice"
        precondition(tools(enabled).contains(tool) && !tools(disabled).contains(tool) && !tools(readOnly).contains(tool))
        let grantIDs = threadIDs(enabled)
        let archiveID = items(call(enabled, "wechat_archive_threads", [:])!)[0]["id"] as! String
        let args: [String: Any] = ["action": "begin", "threadId": grantIDs[recipient]!, "name": identity.name,
                                  "byteCount": bytes.count, "sha256": identity.sha256, "idempotencyKey": "voice-batch"]
        precondition(call(enabled, tool, args.merging(["threadId": archiveID]) { _, new in new }) == nil)
        precondition(call(enabled, tool, args.merging(["quality": "original"]) { _, new in new }) == nil)
        let upload = call(enabled, tool, args)!["uploadId"] as! String
        let first: [String: Any] = ["action": "append", "uploadId": upload, "offset": 0, "data": Data([0]).base64EncodedString()]
        precondition(call(enabled, "wechat_send_file", first) == nil)
        let chunkSize = LocalMCPFileUploads.chunkBytes
        for offset in stride(from: 0, to: bytes.count, by: chunkSize) {
            let part = bytes[offset..<min(offset + chunkSize, bytes.count)]
            let chunk: [String: Any] = ["action": "append", "uploadId": upload, "offset": offset, "data": part.base64EncodedString()]
            precondition(call(enabled, tool, chunk)?["nextOffset"] as? Int == offset + part.count)
        }
        let baseline = disk.bytes
        let request = call(enabled, tool, ["action": "send", "uploadId": upload])!
        let id = UUID(uuidString: request["requestId"] as! String)!
        precondition(request["action"] as? String == "send_voice" && request["status"] as? String == "awaiting_confirmation")
        guard case .sendFile(let selection) = queue.status(id)?.payload, selection.kind == .voice,
              uploads.file(selection, request: id)?.bytes == bytes else { preconditionFailure("Missing frozen voice upload") }
        let forbid = MCPFixtureVoiceSendDriver(account: account) { _ in preconditionFailure("Unexpected submission") }
        let unapproved = await store.submitMCPVoice(prepared, operation: selection.operation, to: recipient,
                                                    permitted: { queue.owns(id) }, using: forbid)
        precondition(unapproved == .notStarted && disk.bytes == baseline && queue.begin(id) != nil)

        var sent: [Int] = []
        let driver = MCPFixtureVoiceSendDriver(account: account) { intent in
            let part = intent.delivery.mcpVoicePart!
            sent.append(part.index)
            precondition(part.total == 2 && store.ownsMCPVoice(intent, operation: selection.operation, to: recipient, prepared: prepared))
            precondition(!store.ownsMCPVoice(intent, operation: selection.operation, to: other, prepared: prepared))
            let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let batch = persisted.messages.filter { $0.delivery?.mcpVoicePart?.batch == part.batch }
            precondition(batch.count == 2 && batch[part.index - 1].delivery?.phase == .submitting)
            precondition(batch[1].delivery?.phase == (part.index == 1 ? .notSubmitted : .submitting))
            return part.index == 1 ? .accepted("91") : .needsReview
        }
        let allowed = { queue.owns(id) && uploads.permitsSend(selection, request: id) }
        disk.denied = true
        let busy = await store.submitMCPVoice(prepared, operation: selection.operation, to: recipient, permitted: allowed, using: driver)
        disk.denied = false
        precondition(busy == .notStarted && sent.isEmpty)
        let outcome = await store.submitMCPVoice(prepared, operation: selection.operation, to: recipient, permitted: allowed, using: driver)
        precondition(outcome == .stopped(confirmed: 1, total: 2, uncertain: true) && sent == [1, 2])
        guard case .recorded(let report) = store.mcpVoiceReceipt(operation: selection.operation, to: recipient, identity: identity)
        else { preconditionFailure("Missing multipart receipt") }
        queue.finish(id, as: .voiceBatch(report))
        let status = call(enabled, "xiaomei_request_status", ["requestId": id.uuidString])!
        precondition(status["status"] as? String == "result_uncertain" && status["confirmedParts"] as? Int == 1 &&
                     status["totalParts"] as? Int == 2)

        let reopened = DemoStore(liveAccount: account, disk: disk)
        let regrant = grant(reopened, LocalMCPRequests(permitted: { true }), allowVoice: true)
        let renewed = args.merging(["threadId": threadIDs(regrant)[recipient]!]) { _, new in new }
        let recovered = call(regrant, tool, renewed)!
        precondition(recovered["existingReceipt"] as? Bool == true && recovered["confirmedParts"] as? Int == 1 &&
                     recovered["status"] as? String == "result_uncertain")
        precondition(call(regrant, tool, renewed.merging(["name": "different.wav"]) { _, new in new }) == nil)
        let noReplay = await reopened.submitMCPVoice(prepared, operation: selection.operation, to: recipient, permitted: { true }, using: forbid)
        precondition(noReplay == .notStarted && sent == [1, 2])
        precondition(LocalMCPRequests.Phase.voiceBatch(.init(confirmed: 1, total: 2, uncertain: false, rejected: true)) == .voicePartial)
        print("LocalMCPVoiceSendChecks: local conversion, balanced multipart outbox, split grant and persisted partial no-replay passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threadIDs(_ service: LocalMCPService) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items(call(service, "wechat_threads", [:])!).map { ($0["title"] as! String, $0["id"] as! String) })
    }
    private static func tools(_ service: LocalMCPService) -> Set<String> {
        Set((rpc(service, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
    }
    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> [String: Any]? {
        guard let result = rpc(service, "tools/call", ["name": name,
            "arguments": args.merging(["accountId": "iphone"]) { a, _ in a }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
    private static func rpc(_ service: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let body = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let reply = service.respond(to: body)
        guard reply.status == 200, let envelope = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
