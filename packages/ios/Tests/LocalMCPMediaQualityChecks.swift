import Foundation

private final class MediaQualityFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum LocalMCPMediaQualityChecks {
    static func main() async throws {
        let account = "fixture_self", peer = "fixture_chat"
        let store = DemoStore(liveAccount: account, disk: MediaQualityFixtureDisk())
        let voice = ChatMessage(id: "1", threadID: peer, body: "语音", outgoing: false, timestamp: 4,
                                attachedVoice: .init(durationMS: 500, protectedPacket: Data([1])))
        let fullCard = LinkCard(kind: .channels, title: nil, summary: "Video and cover", url: nil, source: nil,
                                durationSeconds: 1, channelsPacket: Data([2]), hasChannelsCover: true)
        let coverCard = LinkCard(kind: .channels, title: nil, summary: "Cover only", url: nil, source: nil,
                                 durationSeconds: nil, hasChannelsCover: true, channelsCoverPacket: Data([3]))
        let full = ChatMessage(id: "2", threadID: peer, body: "链接卡片", outgoing: false, timestamp: 3, attachedLink: fullCard)
        let cover = ChatMessage(id: "3", threadID: peer, body: "链接卡片", outgoing: false, timestamp: 2, attachedLink: coverCard)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [voice, full, cover], deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true }), vault = LocalMCPAttachmentDownloads(permitted: { true })
        var cacheRequests: [LocalMediaStatus.Variant] = []
        let wave = VoiceWave.wrap(Data([0, 0, 1, 1]))
        let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        let service = LocalMCPService(store: store, threads: [peer], summaries: nil, requests: queue,
            observeMedia: { row in
                row.attachedVoice != nil ? .init(ready: [.voice]) : .init(channelsCoverAvailable: true, ready: [.channelsCover])
            },
            cachedMedia: { _, variant in
                cacheRequests.append(variant)
                switch variant {
                case .voice: return .ready(.init(bytes: wave, mime: "audio/wav", kind: .audio))
                case .channelsCover: return .ready(.init(bytes: jpeg, mime: "image/jpeg", kind: .image))
                default: return .missing
                }
            }, downloads: vault, archiveDownloadsEnabled: true, archiveThreads: [peer], permitted: { true })!
        let ids = messageIDs(service, archive: false), archived = messageIDs(service, archive: true)
        precondition(ids.count == 3 && archived.count == 3)
        let voiceID = ids[0], videoID = ids[1], coverID = ids[2]
        func media(_ id: String, _ fields: [String: Any]) -> Reply? {
            call(service, "wechat_media", fields.merging(["messageId": id]) { old, _ in old })
        }
        func ask(_ id: String, quality: String, key: String) -> Reply? {
            media(id, ["quality": quality, "download": true, "idempotencyKey": key])
        }
        precondition(media(voiceID, ["quality": "auto"]) == nil)
        precondition(media(voiceID, ["quality": "normal", "variant": "voice"]) == nil)
        let normal = media(voiceID, ["quality": "normal", "includeBytes": true])!
        precondition(normal.object["variant"] as? String == "voice" && normal.blocks[1]["mimeType"] as? String == "audio/wav")
        let notCached = media(voiceID, ["quality": "encoded", "includeBytes": true])!
        precondition(notCached.object["requestedVariant"] as? String == "voiceEncoded" &&
            notCached.object["delivery"] as? String == "not_cached" && notCached.blocks.count == 1)
        precondition(cacheRequests == [.voice])
        let noThumbnail = ask(voiceID, quality: "thumbnail", key: "wrong")!
        precondition(noThumbnail.object["state"] as? String == "unsupported_variant" && queue.current == nil)

        let encodedID = request(ask(voiceID, quality: "encoded", key: "voice-origin"))
        guard let stage = queue.begin(encodedID), case .downloadAttachment(let selection) = stage.payload
        else { preconditionFailure("missing phone approval") }
        precondition(selection.variant == .voiceEncoded && selection.key == voice.key)
        let silk = Data("#!SILK_V3".utf8) + Data([0, 0])
        precondition(VoiceWave.acceptsEncoded(silk) && !VoiceWave.acceptsEncoded(wave))
        let asset = try LocalMCPDownloadAsset(bytes: silk, name: "voice.silk", mime: "audio/silk")
        precondition(vault.install(asset, for: selection, request: encodedID))
        queue.finish(encodedID, as: .attachmentReady)
        let original = media(voiceID, ["transferId": encodedID.uuidString])!
        precondition(original.object["variant"] as? String == "voiceEncoded" &&
            original.object["representation"] as? String == "encoded_audio")
        let resource = original.blocks[1]["resource"] as! [String: Any]
        precondition(resource["mimeType"] as? String == "audio/silk" && resource["blob"] as? String == silk.base64EncodedString())

        let thumbnail = media(videoID, ["quality": "thumbnail", "includeBytes": true])!
        precondition(thumbnail.object["variant"] as? String == "channelsCover" && thumbnail.blocks.count == 2)
        let best = request(ask(videoID, quality: "best", key: "video-best"))
        precondition(queue.status(best).map { entry in
            if case .downloadAttachment(let selection) = entry.payload { return selection.variant == .channels }
            return false
        } == true)
        queue.decline(best)
        precondition(ask(coverID, quality: "normal", key: "not-a-video")?.object["state"] as? String == "unsupported_variant")
        let archiveCover = request(call(service, "wechat_archive_media", [
            "messageId": archived[2], "quality": "thumbnail", "download": true, "idempotencyKey": "archive-cover"
        ]))
        guard let pending = queue.status(archiveCover), case .downloadAttachment(let expected) = pending.payload
        else { preconditionFailure("missing archive cover") }
        precondition(expected.variant == .channelsCover && expected.scope == .archive && expected.key == cover.key)
        precondition(expected.isCurrent(cover, in: store))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [voice.key])
        }
        precondition(media(voiceID, ["transferId": encodedID.uuidString]) == nil && vault.item(encodedID) == nil)
        print("MCP media quality checks passed: strict selection, original SILK, Channels cover and scoped revocation.")
    }

    private struct Reply { let object: [String: Any]; let blocks: [[String: Any]] }

    private static func request(_ reply: Reply?) -> UUID {
        precondition(reply?.object["status"] as? String == "awaiting_confirmation")
        return UUID(uuidString: reply!.object["requestId"] as! String)!
    }

    private static func messageIDs(_ service: LocalMCPService, archive: Bool) -> [String] {
        let thread = (call(service, archive ? "wechat_archive_threads" : "wechat_threads", [:])!.object["items"]
            as! [[String: Any]])[0]["id"] as! String
        let tool = archive ? "wechat_archive_history" : "wechat_history"
        let rows = call(service, tool, ["threadId": thread])!.object["items"] as! [[String: Any]]
        return rows.map { ($0["record"] as! [String: Any])["id"] as! String }
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> Reply? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let blocks = result["content"] as? [[String: Any]], let text = blocks.first?["text"] as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return nil }
        return .init(object: object, blocks: blocks)
    }
}
