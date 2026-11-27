import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class MCPStickerMediaDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPStickerMediaChecks {
    static func main() async throws {
        let account = "fixture_self", thread = "fixture_thread"
        let store = DemoStore(liveAccount: account, disk: MCPStickerMediaDisk())
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "1", threadID: thread, body: "Fixture", outgoing: false, timestamp: 1)
            ], deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true })
        let shelf = LocalMCPSavedStickers(allowBytes: true, permitted: { true })
        let service = LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue,
                                      savedStickers: shelf, stickerReceipt: { _ in nil }, permitted: { true })!
        let blocked = LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue,
                                      savedStickers: LocalMCPSavedStickers(permitted: { true }),
                                      stickerReceipt: { _ in nil }, permitted: { true })!
        let preparation = ["action": "prepare", "idempotencyKey": "pick-one"]
        precondition(call(blocked, preparation) == nil)
        precondition(call(service, preparation.merging(["file": "fixture.gif"]) { _, value in value }) == nil)
        let first = try request(call(service, preparation))
        precondition(call(service, preparation)?.meta["requestId"] as? String == first.uuidString)
        precondition(call(service, ["action": "preview", "preparationId": first.uuidString]) == nil)
        let fixture = try OutgoingSticker.builtin(0)
        let prepared = try LocalMCPStickerAsset(fixture.original, expected: fixture.id)
        let badIdentity = String(repeating: "0", count: 32)
        precondition((try? LocalMCPStickerAsset(fixture.original, expected: badIdentity)) == nil)
        precondition(queue.begin(first)?.payload == .stickerMedia(.prepare))
        precondition(shelf.share(prepared, as: .prepared(first.uuidString)))
        queue.finish(first, as: .stickerMediaReady)
        let poll = rpc(service, "xiaomei_request_status", ["requestId": first.uuidString])
        precondition(poll?.meta["preparationId"] as? String == first.uuidString)
        let animated = call(service, ["action": "preview", "preparationId": first.uuidString])!
        precondition(animated.meta["source"] as? String == "sampled_frames")
        precondition(animated.blocks.count == 2 && animated.blocks[1]["mimeType"] as? String == "image/png")
        let preview = Data(base64Encoded: animated.blocks[1]["data"] as! String)!
        let previewSource = CGImageSourceCreateWithData(preview as CFData, nil)!
        let visual = CGImageSourceCreateImageAtIndex(previewSource, 0, nil)!
        precondition(visual.width == 4 * visual.height)
        let add = try request(call(service, ["action": "add", "preparationId": first.uuidString, "idempotencyKey": "save-it"]))
        guard let attempt = queue.status(add), case .savedSticker(let reviewed) = attempt.payload
        else { preconditionFailure("missing prepared add approval") }
        precondition(reviewed.preparation == first.uuidString && reviewed.edit == .save(prepared.digest) && reviewed.original == nil)
        queue.decline(add)

        let original = try png()
        precondition(original.count > LocalMCPMediaCopy.maximumBytes)
        let digest = AttachedSticker.identity(original)
        let saved = try LocalMCPStickerAsset(original, expected: digest)
        shelf.install(try snapshot([digest]))
        let token = shelf.snapshot!.tokens[0]
        precondition(call(service, ["action": "download", "stickerId": token]) == nil)
        var export: [String: Any] = ["action": "download", "stickerId": token, "idempotencyKey": "share-saved"]
        let requestID = try request(call(service, export))
        precondition(shelf.asset(.saved(token)) == nil)
        precondition(queue.begin(requestID)?.payload == .stickerMedia(.saved(token: token, digest: digest)))
        precondition(!shelf.share(prepared, as: .saved(token)))
        precondition(shelf.share(saved, as: .saved(token)))
        queue.finish(requestID, as: .stickerMediaReady)
        let still = call(service, ["action": "preview", "stickerId": token])!
        precondition(still.meta["source"] as? String == "representative_still" && still.blocks.count == 2)
        let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        var output = Data(), next: Int? = 0
        while let offset = next {
            export["offset"] = offset
            let chunk = call(service, export)!
            guard let resource = chunk.blocks[1]["resource"] as? [String: Any],
                  let base64 = resource["blob"] as? String, let bytes = Data(base64Encoded: base64)
            else { preconditionFailure("missing original chunk") }
            precondition(resource["mimeType"] as? String == "image/png" && chunk.meta["sha256"] as? String == hash)
            precondition(chunk.meta["offset"] as? Int == offset && chunk.meta["byteCount"] as? Int == original.count)
            precondition(bytes.count <= LocalMCPMediaCopy.maximumBytes && bytes.count > 0 && offset == output.count)
            output.append(bytes)
            next = chunk.meta["nextOffset"] as? Int
        }
        precondition(output == original)
        export["offset"] = original.count
        precondition(call(service, export) == nil)
        shelf.install(try snapshot([]))
        precondition(call(service, ["action": "preview", "stickerId": token]) == nil)
        precondition(call(service, ["action": "download", "preparationId": first.uuidString]) != nil)
        service.stop()
        precondition(shelf.asset(.prepared(first.uuidString)) == nil && shelf.asset(.saved(token)) == nil)
        print("MCP sticker media checks passed: separate sharing, bounded samples, exact original and SHA-256, prepared add, and grant revocation.")
    }

    private enum Invalid: Error { case testFixture }

    private static func request(_ reply: Reply?) throws -> UUID {
        guard let reply, reply.meta["status"] as? String == "awaiting_confirmation", reply.blocks.count == 1,
              let raw = reply.meta["requestId"] as? String, let id = UUID(uuidString: raw) else { throw Invalid.testFixture }
        return id
    }

    private static func snapshot(_ ids: [String]) throws -> StickerLibraryResult {
        try JSONDecoder().decode(StickerLibraryResult.self, from: JSONSerialization.data(withJSONObject: ["saved": ids]))
    }

    private static func png() throws -> Data {
        let side = 256
        var pixels = Data(count: side * side * 4)
        pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var state: UInt32 = 927_511
            for i in 0..<raw.count {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                raw[i] = i % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: state)
            }
        }
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Invalid.testFixture }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw Invalid.testFixture }
        return data as Data
    }

    private struct Reply {
        let meta: [String: Any]
        let blocks: [[String: Any]]
    }

    private static func call(_ service: LocalMCPService, _ args: [String: Any]) -> Reply? {
        rpc(service, "wechat_stickers", args)
    }

    private static func rpc(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> Reply? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let blocks = result["content"] as? [[String: Any]], let text = blocks.first?["text"] as? String,
              let meta = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return .init(meta: meta, blocks: blocks)
    }
}
