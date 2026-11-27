import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class MCPImageDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !denied else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MCPFixturePictureDriver: PictureSubmissionDriver {
    let account: String
    let submit: (PictureSubmission) -> TextSubmissionOutcome
    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome { submit(intent) }
}

@main
@MainActor
private enum LocalMCPImageSendChecks {
    static func main() async throws {
        let disk = MCPImageDisk(), account = "fixture_self", peer = "fixture_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "10", threadID: peer, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        let bytes = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let identity = MCPFileIdentity(name: "fixture.jpg", count: bytes.count, sha256: MCPFileIdentity.digest(bytes))!
        let source = try OutgoingFile(name: identity.name, bytes: bytes)
        let standard = try MCPPreparedPicture.prepare(source, identity: identity, quality: .standard)
        let original = try MCPPreparedPicture.prepare(source, identity: identity, quality: .original)
        precondition(standard.photo.picture.original == nil && standard.thumbnail.width > 0)
        precondition(original.photo.picture.originalSource?.sha256 == identity.sha256 &&
                     original.photo.picture.original?.staging.ready == true && !original.photo.picture.convertedToJPEG)

        let input = CGImageSourceCreateWithData(bytes as CFData, nil)!
        let png = NSMutableData()
        let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, CGImageSourceCreateImageAtIndex(input, 0, nil)!, nil)
        precondition(CGImageDestinationFinalize(output))
        let pngFile = try OutgoingFile(name: "fixture.png", bytes: png as Data)
        let pngID = MCPFileIdentity(name: pngFile.name, count: pngFile.bytes.count, sha256: MCPFileIdentity.digest(pngFile.bytes))!
        let converted = try MCPPreparedPicture.prepare(pngFile, identity: pngID, quality: .original)
        precondition(converted.photo.picture.convertedToJPEG &&
                     converted.photo.picture.originalSource?.sha256 != pngID.sha256 && converted.thumbnail.width > 0)
        let invalid = try OutgoingFile(name: "bad.jpg", bytes: Data([0xff, 0xd8, 0xff, 0x00, 0xff, 0xd9]))
        let invalidID = MCPFileIdentity(name: invalid.name, count: invalid.bytes.count, sha256: MCPFileIdentity.digest(invalid.bytes))!
        precondition((try? MCPPreparedPicture.prepare(invalid, identity: invalidID, quality: .standard)) == nil)
        precondition((try? MCPPreparedPicture.prepare(source, identity: invalidID, quality: .original)) == nil)

        let queue = LocalMCPRequests(permitted: { true }), uploads = LocalMCPFileUploads(permitted: { true })
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, fileUploads: uploads,
                                      allowFileUploads: false, allowImageUploads: true, permitted: { true })!
        let disabled = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue, fileUploads: uploads,
                                       permitted: { true })!
        let tool = "wechat_send_image"
        precondition(tools(service).contains(tool) && !tools(service).contains("wechat_send_file") && !tools(disabled).contains(tool))
        let initial = disk.bytes
        let begin: [String: Any] = ["action": "begin", "threadId": threadID(service), "name": identity.name,
                                    "byteCount": identity.count, "sha256": identity.sha256, "idempotencyKey": "image", "quality": "original"]
        precondition(call(service, tool, begin.merging(["quality": "thumbnail"]) { _, new in new }) == nil)
        let upload = call(service, tool, begin)!["uploadId"] as! String
        let slice = LocalMCPFileUploads.chunkBytes
        for offset in stride(from: 0, to: bytes.count, by: slice) {
            let chunk = bytes[offset..<min(offset + slice, bytes.count)]
            let args: [String: Any] = ["action": "append", "uploadId": upload, "offset": offset, "data": chunk.base64EncodedString()]
            precondition(call(service, "wechat_send_file", args) == nil && call(disabled, "wechat_send_file", args) == nil)
            precondition(call(service, tool, args)?["nextOffset"] as? Int == offset + chunk.count)
        }
        let pending = call(service, tool, ["action": "send", "uploadId": upload])!
        let id = UUID(uuidString: pending["requestId"] as! String)!
        precondition(pending["quality"] as? String == "original" && pending["action"] as? String == "send_image" &&
                     pending["status"] as? String == "awaiting_confirmation" && disk.bytes == initial)
        guard case .sendFile(let selection) = queue.status(id)?.payload, selection.kind == .image(.original),
              let file = uploads.file(selection, request: id) else { preconditionFailure("Missing frozen image") }
        let prepared = try MCPPreparedPicture.prepare(file, identity: selection.identity, quality: .original)
        let forbid = MCPFixturePictureDriver(account: account) { _ in preconditionFailure("Must not submit") }
        let notApproved = await store.submitMCPPicture(prepared, operation: selection.operation, to: peer,
                                                        permitted: { queue.owns(id) }, using: forbid)
        precondition(notApproved == nil && queue.begin(id) != nil && disk.bytes == initial)
        var sends = 0
        let driver = MCPFixturePictureDriver(account: account) { intent in
            sends += 1
            precondition(store.ownsMCPPicture(intent, operation: selection.operation, to: peer, prepared: prepared))
            precondition(!store.ownsMCPPicture(intent, operation: selection.operation, to: peer, prepared: standard))
            let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let stored = snapshot.messages.first { $0.delivery?.operation == selection.operation }
            precondition(stored?.localPicture == true && stored?.delivery?.mcpPictureFingerprint == prepared.quality.fingerprint(identity))
            precondition(stored?.originalPhotoSource?.sha256 == identity.sha256)
            return .accepted("55")
        }
        let allowed = { queue.owns(id) && uploads.permitsSend(selection, request: id) }
        disk.denied = true
        let blocked = await store.submitMCPPicture(prepared, operation: selection.operation, to: peer, permitted: allowed, using: driver)
        disk.denied = false
        precondition(blocked == nil && sends == 0)
        let result = await store.submitMCPPicture(prepared, operation: selection.operation, to: peer, permitted: allowed, using: driver)
        queue.finish(id, as: .delivery(result))
        precondition(result == .accepted && sends == 1)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let regrant = LocalMCPService(store: reopened, threads: [peer], summaries: nil, requests: .init(permitted: { true }),
                                      fileUploads: .init(permitted: { true }), allowImageUploads: true, permitted: { true })!
        let resumed = begin.merging(["threadId": threadID(regrant)]) { _, new in new }
        precondition(call(regrant, tool, resumed)?["status"] as? String == "service_accepted")
        precondition(call(regrant, tool, resumed.merging(["quality": "standard"]) { _, new in new }) == nil)
        let duplicate = await reopened.submitMCPPicture(prepared, operation: selection.operation, to: peer, permitted: { true }, using: forbid)
        precondition(duplicate == .accepted && sends == 1)
        print("LocalMCPImageSendChecks: preview validation, standard and original conversion, split grant, durable quality binding and no replay passed")
    }

    private static func threadID(_ service: LocalMCPService) -> String {
        (call(service, "wechat_threads", [:])!["items"] as! [[String: Any]])[0]["id"] as! String
    }

    private static func tools(_ service: LocalMCPService) -> [String] {
        (rpc(service, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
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
