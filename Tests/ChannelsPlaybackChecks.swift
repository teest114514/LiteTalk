import AVFoundation
import Foundation

private final class ChannelsDisk: InboxPersistence {
    var stored: Data?
    func load() throws -> Data? { stored }
    func save(_ data: Data) throws { stored = data }
}

@MainActor @main
private enum ChannelsPlaybackChecks {
    static func main() async throws {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value
            var result: [UInt8] = []
            repeat {
                let last = value < 128
                result.append(UInt8(value & 127) | (last ? 0 : 128))
                value >>= 7
            } while value != 0
            return result
        }
        func bytes(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] {
            varint((field << 3) | 2) + varint(UInt64(payload.count)) + payload
        }
        func scalar(_ field: UInt64, _ value: UInt64) -> [UInt8] { varint(field << 3) + varint(value) }
        func sk(_ input: String) -> [UInt8] { bytes(1, Array(input.utf8)) }
        let account = "fixture_account"
        let thread = "peer"
        let xml = """
        <msg><appmsg><type>51</type><title>Wrong</title><url>https://unused.invalid/</url>
        <finderFeed><objectId>18446744073709551000</objectId><feedType>4</feedType><mediaCount>1</mediaCount>
        <objectNonceId>12345678901234567890_0_retrieval</objectNonceId><desc>已收到的视频</desc><nickname>作者</nickname>
        <mediaList><media><mediaType>4</mediaType><url>https://unused.invalid/media</url><videoPlayDuration>11</videoPlayDuration></media></mediaList>
        </finderFeed></appmsg></msg>
        """
        let fields = [scalar(1, 1), bytes(2, sk(thread)), bytes(3, sk(account)), scalar(4, 49),
                      bytes(5, sk(xml)), scalar(6, 0), scalar(7, 0), bytes(8, scalar(1, 0)),
                      scalar(9, 100), scalar(12, 56)]
        let packet = Array(fields.joined())
        let deferred = DeferredCommand(kind: 5, payload: packet)
        let page = try RustSync.reproject([deferred], account: account)
        let projected = page.messages[0]
        guard let playable = projected.attachedLink else { preconditionFailure("missing link projection") }
        precondition(playable.channelsPacket == Data(packet) && playable.destination == nil)
        precondition(playable.source == "作者" && playable.title == nil && playable.canSend == false)
        precondition(page.deferred.isEmpty)

        var oldCard = playable
        oldCard.channelsPacket = nil
        var oldMessage = projected
        oldMessage.attachedLink = oldCard
        let disk = ChannelsDisk()
        disk.stored = try JSONEncoder().encode(InboxSnapshot(account: account, messages: [oldMessage],
                                                           deferred: [deferred], unread: [thread: 1]))
        let store = DemoStore(liveAccount: account, disk: disk)
        precondition(store.channelsCard(for: projected.key) == playable && store.snapshot.deferred.isEmpty)
        precondition(store.unread(in: thread) == 1 && store.history(thread).count == 1)
        precondition(store.channelsCard(for: .init(threadID: "another", serverOrLocalID: projected.id)) == nil)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [42], hasMore: false, messages: [], deferred: [], recalls: [projected.key])
        }
        precondition(store.channelsCard(for: projected.key) == nil)
        precondition(store.snapshot.messages[0].protectedAttachmentBytes == 0)

        let movieData = try RustSync.result(maximum: OutgoingVideo.maxBytes, copy: xm_demo_video)
        var clip: PrivateClip? = try PrivateClip()
        try clip!.write(movieData, maxBytes: PrivateClip.channelsMaxBytes)
        let url = clip!.url
        precondition(url.isFileURL && FileManager.default.fileExists(atPath: url.path))
        clip = nil
        precondition(!FileManager.default.fileExists(atPath: url.path))
        try await checkExport(movieData, account: account, key: projected.key, card: playable)
        print("Channels checks passed: card scope, playable MP4 staging, export identity checks, and temporary cleanup.")
    }

    private static func checkExport(_ data: Data, account: String, key: MessageKey,
                                    card: LinkCard) async throws {
        guard let source = ChannelsVideoSource(account: account, key: key, card: card)
        else { preconditionFailure("invalid source fixture") }
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("channels-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = AccountMediaCache(root: cacheRoot)
        let slot = AccountMediaCache.Slot(account: account, key: key, variant: "channels-video", packet: source.packet)
        await cache.save(slot, data: data, format: "mp4")
        func cachedCopy() async throws -> StagedChannelsVideo {
            let stage = try StagedChannelsVideo.makeStaging()
            let hit = await cache.restore(slot, to: stage, formats: ["mp4"])!
            precondition(hit.bytes == UInt64(data.count) && hit.sha256 == MCPFileIdentity.digest(data))
            return try await .validate(stage, receipt: .init(byteCount: hit.bytes, sha256: hit.sha256), source: source)
        }
        var staged: StagedChannelsVideo? = try await cachedCopy()
        let url = staged!.url
        precondition(url.lastPathComponent == "视频号视频.mp4")
        precondition(staged!.byteCount == UInt64(data.count))
        let identical = try Data(contentsOf: url)
        precondition(identical == data)
        precondition(PhotosMediaSource(channels: staged!)?.ready == true)
        precondition(staged!.canExport(account: account, key: key, card: card))
        precondition(!staged!.canExport(account: "another", key: key, card: card))
        precondition(!staged!.canExport(account: account,
                                        key: .init(threadID: "another", serverOrLocalID: key.serverOrLocalID), card: card))
        precondition(!staged!.canExport(account: account,
                                        key: .init(threadID: key.threadID, serverOrLocalID: "42"), card: card))
        precondition(!staged!.canExport(account: account, key: key, card: nil))
        var different = card
        different.channelsPacket = Data([1, 2, 3])
        precondition(!staged!.canExport(account: account, key: key, card: different))
        var coverUpdated = card
        coverUpdated.hasChannelsCover = true
        precondition(staged!.canExport(account: account, key: key, card: coverUpdated))

        // A replacement at the same path with the same bytes is not the verified file.
        let replacement = url.deletingLastPathComponent().appendingPathComponent("temporary.mp4")
        try FileManager.default.moveItem(at: url, to: replacement)
        try data.write(to: url)
        precondition(!staged!.canExport(account: account, key: key, card: card))
        staged = nil
        precondition(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))

        let reopened = try await cachedCopy()
        precondition(reopened.ready, "opening or exporting a cached copy must not mutate the cache")
        let fixture = try StagedChannelsVideo.makeStaging()
        let invalidData = Data("not a movie".utf8)
        let claimed = AttachmentReceipt(byteCount: UInt64(invalidData.count), sha256: MCPFileIdentity.digest(invalidData))
        let incomplete = try? await StagedChannelsVideo.validate(fixture, receipt: claimed, source: source)
        let output = FileHandle(fileDescriptor: fixture.descriptor, closeOnDealloc: false)
        try output.write(contentsOf: invalidData)
        let invalid = try? await StagedChannelsVideo.validate(fixture, receipt: claimed, source: source)
        precondition(incomplete == nil && invalid == nil)
    }
}
