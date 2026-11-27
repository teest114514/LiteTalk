import AVFoundation
import Foundation

private final class MCPVideoDisk: InboxPersistence {
    var bytes: Data?
    var deny = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !deny else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixtureVideoDriver: VideoSubmissionDriver {
    let account: String
    let submit: (VideoSubmission) -> TextSubmissionOutcome
    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome { submit(intent) }
}

@main
@MainActor
private enum LocalMCPVideoSendChecks {
    static func main() async throws {
        let fixture = DemoStore(source: FixturePacketSource(), disk: MCPVideoDisk())
        fixture.refresh()
        let bytes = try fixture.demoVideo(for: .init(threadID: "demo_notes", serverOrLocalID: "1014"), copy: .standard)
        let identity = MCPFileIdentity(name: "fixture.mp4", count: bytes.count, sha256: MCPFileIdentity.digest(bytes))!
        let file = try OutgoingFile(name: identity.name, bytes: bytes)
        let normal = try await MCPPreparedVideo.prepare(file, identity: identity, quality: .standard)
        let original = try await MCPPreparedVideo.prepare(file, identity: identity, quality: .original)
        let playable = try await normal.playback.asset.load(.isPlayable)
        precondition(normal.video.original == nil && normal.video.seconds > 0 && playable)
        let staged = try Data(contentsOf: original.video.original!.staging.url)
        precondition(staged == bytes && original.video.summary.originalSource?.sha256 == identity.sha256)
        let compatibleCopy = try Data(contentsOf: original.playback.url)
        precondition(compatibleCopy == original.video.movie)
        let renamed = try OutgoingFile(name: "fixture.bin", bytes: bytes)
        let renamedID = MCPFileIdentity(name: renamed.name, count: bytes.count, sha256: identity.sha256)!
        let badFormat = try? await MCPPreparedVideo.prepare(renamed, identity: renamedID, quality: .original)
        let badIdentity = try? await MCPPreparedVideo.prepare(file, identity: renamedID, quality: .standard)
        precondition(badFormat == nil && badIdentity == nil)

        let disk = MCPVideoDisk(), account = "fixture_self", peer = "fixture_peer", archive = "archive_only"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "10", threadID: peer, body: "Fixture", outgoing: false, timestamp: 1_700_000_000),
                .init(id: "11", threadID: archive, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true }), uploads = LocalMCPFileUploads(permitted: { true })
        let svc = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, fileUploads: uploads,
                                 allowImageUploads: true, allowVideoUploads: true, archiveThreads: [archive], permitted: { true })!
        let denied = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, fileUploads: uploads,
                                    allowFileUploads: false, allowVideoUploads: false, permitted: { true })!
        let tool = "wechat_send_video"
        precondition(tools(svc).isSuperset(of: [tool, "wechat_send_file", "wechat_send_image"]) && !tools(denied).contains(tool))
        let archiveToken = items(call(svc, "wechat_archive_threads", [:])!)[0]["id"] as! String
        let grantToken = threadID(svc)
        let args: [String: Any] = ["action": "begin", "threadId": grantToken, "name": identity.name, "quality": "original",
                                  "byteCount": identity.count, "sha256": identity.sha256, "idempotencyKey": "movie-once"]
        precondition(call(svc, tool, args.merging(["threadId": archiveToken]) { _, new in new }) == nil)
        precondition(call(svc, tool, args.merging(["quality": "thumbnail"]) { _, new in new }) == nil)
        let upload = call(svc, tool, args)!["uploadId"] as! String
        let append: [String: Any] = ["action": "append", "uploadId": upload, "offset": 0, "data": bytes.base64EncodedString()]
        precondition(call(svc, "wechat_send_file", append) == nil && call(svc, "wechat_send_image", append) == nil)
        precondition(call(svc, tool, append)?["nextOffset"] as? Int == identity.count)
        let before = disk.bytes
        let proposal = call(svc, tool, ["action": "send", "uploadId": upload])!
        let id = UUID(uuidString: proposal["requestId"] as! String)!
        precondition(proposal["action"] as? String == "send_video" && proposal["quality"] as? String == "original" &&
                     proposal["status"] as? String == "awaiting_confirmation")
        guard case .sendFile(let selection) = queue.status(id)?.payload, selection.kind == .video(.original),
              uploads.file(selection, request: id)?.bytes == bytes else { preconditionFailure("Missing video review") }
        let forbidden = MCPFixtureVideoDriver(account: account) { _ in preconditionFailure("Unexpected send") }
        let notApproved = await store.submitMCPVideo(original, operation: selection.operation, to: peer,
                                                      permitted: { queue.owns(id) }, using: forbidden)
        precondition(notApproved == nil && disk.bytes == before && queue.begin(id) != nil)
        var dispatched = 0
        let driver = MCPFixtureVideoDriver(account: account) { intent in
            dispatched += 1
            precondition(store.ownsMCPVideo(intent, operation: selection.operation, to: peer, prepared: original))
            precondition(!store.ownsMCPVideo(intent, operation: selection.operation, to: peer, prepared: normal))
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let row = saved.messages.first { $0.delivery?.operation == selection.operation }
            precondition(row?.attachedVideo == original.video.summary &&
                         row?.delivery?.mcpVideoFingerprint == original.quality.mcpFingerprint(identity))
            return .needsReview
        }
        let allowed = { queue.owns(id) && uploads.permitsSend(selection, request: id) }
        disk.deny = true
        let blocked = await store.submitMCPVideo(original, operation: selection.operation, to: peer, permitted: allowed, using: driver)
        disk.deny = false
        precondition(blocked == nil && dispatched == 0)
        let uncertain = await store.submitMCPVideo(original, operation: selection.operation, to: peer, permitted: allowed, using: driver)
        queue.finish(id, as: .delivery(uncertain))
        precondition(uncertain == .needsReview && dispatched == 1)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let resumed = LocalMCPService(store: reopened, threads: [peer], summaries: nil, requests: .init(permitted: { true }),
                                      fileUploads: .init(permitted: { true }), allowVideoUploads: true, permitted: { true })!
        let renewed = args.merging(["threadId": threadID(resumed)]) { _, new in new }
        precondition(call(resumed, tool, renewed)?["status"] as? String == "result_uncertain")
        precondition(call(resumed, tool, renewed.merging(["quality": "normal"]) { _, new in new }) == nil)
        let noReplay = await reopened.submitMCPVideo(original, operation: selection.operation, to: peer, permitted: { true }, using: forbidden)
        precondition(noReplay == .needsReview && dispatched == 1)
        print("LocalMCPVideoSendChecks: compatible playback, preserved original, separate grant, durable quality binding and no uncertain replay passed")
    }

    private static func items(_ page: [String: Any]) -> [[String: Any]] { page["items"] as! [[String: Any]] }
    private static func threadID(_ service: LocalMCPService) -> String {
        items(call(service, "wechat_threads", [:])!)[0]["id"] as! String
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
