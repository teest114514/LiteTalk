import Foundation

private final class SettingsDisk: InboxPersistence {
    var bytes: Data?
    var rejectsWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectsWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum MediaDownloadChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--account-storage-only") {
            try await checkAccountCache()
            try await checkCacheRecency()
            print("Account media cache SQLite, integrity, recency, and storage isolation checks passed.")
            return
        }
        let unit = MediaDownloadPolicy.mib
        let wifi = MediaDownloadPolicy(mode: .wifi, limitBytes: unit)
        let all = MediaDownloadPolicy(mode: .any, limitBytes: unit)
        let home = MediaDownloadNetwork(available: true, wifi: true)
        let cellular = MediaDownloadNetwork(available: true, cellular: true, expensive: true)
        let hotspot = MediaDownloadNetwork(available: true, wifi: true, expensive: true)
        let lowData = MediaDownloadNetwork(available: true, wifi: true, constrained: true)
        precondition(MediaDownloadPolicy().allows(home, foreground: true) && MediaDownloadPolicy().mode == .wifi)
        precondition(MediaDownloadPolicy().visiblePolicy.allows(home, foreground: true))
        precondition(!MediaDownloadPolicy().visiblePolicy.allows(cellular, foreground: true))
        precondition(!MediaDownloadPolicy(mode: .off, loadVisiblePreviews: false).visiblePolicy.allows(home, foreground: true))
        precondition(ConversationMediaTileSize.fitting(width: 1920, height: 1080) == CGSize(width: 210, height: 145))
        precondition(ConversationMediaTileSize.fitting(width: 1080, height: 1920) == CGSize(width: 145, height: 200))
        precondition(wifi.allows(home, foreground: true) && !wifi.allows(home, foreground: false))
        precondition(!wifi.allows(cellular, foreground: true) && !wifi.allows(hotspot, foreground: true))
        precondition(!all.allows(cellular, foreground: true) && !all.allows(lowData, foreground: true) && all.wifiOnly == wifi)
        precondition(!all.allows(.init(), foreground: true))
        precondition(!wifi.admits(nil) && !wifi.admits(0) && wifi.admits(unit) && !wifi.admits(unit + 1))

        let disk = SettingsDisk()
        let store = DemoStore(liveAccount: "account", disk: disk)
        precondition(store.mediaDownloadPolicy.mode == .wifi && store.saveMediaDownloadPolicy(wifi))
        disk.rejectsWrites = true
        precondition(!store.saveMediaDownloadPolicy(.init(mode: .off)) && store.mediaDownloadPolicy == wifi)
        disk.rejectsWrites = false
        precondition(DemoStore(liveAccount: "account", disk: disk).mediaDownloadPolicy == wifi)
        precondition(DemoStore(liveAccount: "other", disk: disk).mediaDownloadPolicy.mode == .wifi)
        precondition(!store.saveMediaDownloadPolicy(.init(mode: .any, limitBytes: UInt64.max)))
        precondition(store.saveMediaDownloadPolicy(.init(mode: .off)))
        precondition(DemoStore(liveAccount: "account", disk: disk).mediaDownloadPolicy.mode == .off)
        precondition(store.saveMediaDownloadPolicy(all))
        precondition(DemoStore(liveAccount: "account", disk: disk).mediaDownloadPolicy == wifi)

        let packet = Data([0x55])
        let photo = AttachedPicture(variants: [.original], protectedPacket: packet)
        let picture = ChatMessage(id: "1", threadID: "peer", body: "图片", outgoing: false,
                                  timestamp: 1, attachedImage: photo)
        precondition(AutomaticMediaItem.plans(picture, policy: wifi, originalBytes: { nil }).isEmpty)
        precondition(AutomaticMediaItem.plans(picture, policy: wifi, originalBytes: { unit + 1 }).isEmpty)
        precondition(AutomaticMediaItem.plans(picture.redacted(), policy: wifi, originalBytes: { 12 }).isEmpty)
        precondition(AutomaticMediaItem.plans(picture, policy: wifi, originalBytes: { 12 }).first?.offer == .original(photo, bytes: 12))
        let previewable = AttachedPicture(variants: [.standard, .thumbnail, .original], protectedPacket: packet)
        let previews = ChatMessage(id: "3", threadID: "peer", body: "图片", outgoing: false,
                                   timestamp: 1, attachedImage: previewable)
        let two = AutomaticMediaItem.plans(previews, policy: wifi, originalBytes: { 128 }) { kind, _ in
            kind == "standard" ? unit + 1 : 72
        }
        precondition(two.map(\.offer) == [.preview(previewable, .thumbnail, bytes: 72), .original(previewable, bytes: 128)])
        precondition(Set(two.map(\.slot)).count == 2)
        let copies: [VideoCopy] = [.init(kind: .original, byteCount: 512), .init(kind: .standard, byteCount: 1024)]
        let movie = AttachedVideo(seconds: 5, copies: copies, protectedPacket: packet)
        let video = ChatMessage(id: "2", threadID: "peer", body: "视频", outgoing: false,
                                timestamp: 1, attachedVideo: movie)
        precondition(AutomaticMediaItem.plans(video, policy: wifi, originalBytes: { nil }).first?.offer == .movie(movie, copies[1]))

        var cache = AutomaticMediaCache()
        let tenMiB = 10 * unit
        let big = MediaDownloadPolicy(mode: .any, limitBytes: tenMiB)
        func item(_ id: Int, bytes: UInt64, outgoing: Bool = false) -> AutomaticMediaItem? {
            let file = AttachedFile(name: "fixture.txt", byteCount: bytes, protectedPacket: packet)
            let row = ChatMessage(id: String(id), threadID: "peer", body: "文件", outgoing: outgoing,
                                  timestamp: 2, attachedFile: file)
            return AutomaticMediaItem.plans(row, policy: big, originalBytes: { nil }).first
        }
        precondition(item(1, bytes: 12, outgoing: true) == nil)
        for id in 10...13 {
            let candidate = item(id, bytes: tenMiB)!
            guard case .file(let file) = candidate.offer else { preconditionFailure("file offer") }
            let staging = try AttachmentStaging(file: file)
            cache.insert(candidate, copy: .file(staging))
            precondition(!cache.entries.contains { $0.item.key == candidate.key }, "partial copy reached cache")
            // Simulate the final size of synthetic, already verified transport output.
            try FileHandle(fileDescriptor: staging.descriptor, closeOnDealloc: false).truncate(atOffset: tenMiB)
            cache.insert(candidate, copy: .file(staging))
        }
        precondition(cache.bytes == 30 * unit && cache.entries.map { $0.item.key.serverOrLocalID } == ["11", "12", "13"])
        cache.retain { $0.key.serverOrLocalID != "12" }
        precondition(cache.bytes == 20 * unit && cache.entries.map { $0.item.key.serverOrLocalID } == ["11", "13"])

        let voice = AttachedVoice(durationMS: 800, protectedPacket: packet)
        let voiceRow = ChatMessage(id: "14", threadID: "peer", body: "语音", outgoing: false,
                                    timestamp: 2, attachedVoice: voice)
        let voiceItem = AutomaticMediaItem.plans(voiceRow, policy: wifi, originalBytes: { nil }) { kind, packet in
            precondition(kind == "voice" && packet == Data([0x55]))
            return 200
        }.first!
        let wav = VoiceWave.wrap(Data(count: 16000))
        cache.insert(voiceItem, copy: .voice(wav))
        precondition(cache.bytes == 20 * unit + UInt64(wav.count), "cache uses decoded WAVE size, not the encoded reservation")
        let sticker = AttachedSticker(digest: "0123456789abcdef0123456789abcdef", protectedPacket: packet)
        let stickerRow = ChatMessage(id: "15", threadID: "peer", body: "表情", outgoing: false,
                                     timestamp: 2, attachedSticker: sticker)
        let stickerItem = AutomaticMediaItem.plans(stickerRow, policy: wifi, originalBytes: { nil }) { kind, _ in
            precondition(kind == "sticker" || kind == "sticker_length")
            return kind == "sticker" ? 16 : 8
        }.first!
        precondition(stickerItem.offer.bytes == 16 &&
                     AutomaticMediaCopy.sticker(Data(count: 8)).matches(stickerItem.offer) &&
                     !AutomaticMediaCopy.sticker(Data(count: 16)).matches(stickerItem.offer))
        cache.insert(stickerItem, copy: .sticker(Data(count: 7)))
        precondition(!cache.entries.contains { $0.item.key == stickerItem.key })

        let file = item(16, bytes: 12)!
        try checkActivity(file: file, preview: two[0], original: two[1], voice: voiceItem)
        checkVisibleHistory(policy: wifi, packet: packet, photo: previews, originalPhoto: picture, video: video,
                            voice: voiceRow, sticker: stickerRow, arrival: file, preview: two[0])
        try await checkAccountCache()
        try await checkCacheRecency()
        print("Media download checks passed: visible-history queue, policy, progress, and persistent account cache.")
    }

    private static func checkAccountCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = AccountMediaCache(root: root)
        let key = MessageKey(threadID: "fixture-thread", serverOrLocalID: "42")
        let packet = Data([0x55])
        let bytes = Data([1, 2, 3, 4])
        let slot = AccountMediaCache.Slot(account: "first", key: key, variant: "wave", packet: packet)
        await a.save(slot, data: bytes, format: "voice")
        let reopened = AccountMediaCache(root: root)
        let cached = await reopened.load(slot, format: "voice", maximum: 16)
        precondition(cached == bytes)
        let used = await reopened.storageUsage(account: "first")
        let otherUsage = await reopened.storageUsage(account: "second")
        precondition((used?.logicalBytes ?? 0) >= Int64(bytes.count) && (used?.allocatedBytes ?? 0) > 0)
        precondition((used?.fileCount ?? 0) >= 2 && used?.partial == false)
        precondition(otherUsage == LocalStorageFootprint())
        for mismatch in [
            AccountMediaCache.Slot(account: "second", key: key, variant: "wave", packet: packet),
            AccountMediaCache.Slot(account: "first", key: .init(threadID: "other", serverOrLocalID: "42"),
                                   variant: "wave", packet: packet),
            AccountMediaCache.Slot(account: "first", key: key, variant: "silk", packet: packet),
            AccountMediaCache.Slot(account: "first", key: key, variant: "wave", packet: Data([0x56])),
        ] {
            let denied = await reopened.load(mismatch, format: "voice", maximum: 16)
            precondition(denied == nil)
        }
        let tooSmall = await reopened.load(slot, format: "voice", maximum: 3)
        precondition(tooSmall == nil)

        let frame = try Data(contentsOf: URL(fileURLWithPath:
            "../native-client-rust/crates/wechat-simulator/fixtures/sticker.gif"))
        let payload = PicturePreviewPayload.motion(.init(frames: [
            .init(image: frame, milliseconds: 20), .init(image: frame, milliseconds: 150)
        ], cycles: 2))
        let preview = AccountMediaCache.Slot(account: "first", key: key, variant: "picture-preview-standard", packet: packet)
        await reopened.save(preview, data: try PropertyListEncoder().encode(payload), format: "preview")
        let restored = await a.load(preview, format: "preview", maximum: 2 * 1024 * 1024)
        if case .motion(let motion) = try PropertyListDecoder().decode(PicturePreviewPayload.self, from: restored!) {
            precondition(motion.cycles == 2 && motion.frames.map(\.milliseconds) == [20, 150] &&
                         motion.frames.allSatisfy { $0.image == frame })
        } else { preconditionFailure("the persisted preview must preserve animated frame metadata") }

        let file = AccountMediaCache.Slot(account: "first", key: key, variant: "file", packet: packet)
        let input = try AttachmentStaging(name: "fixture.txt", boundary: .exact(4), readable: false)
        try input.writeDemo(bytes)
        let receipt = AttachmentReceipt(byteCount: 4, sha256: MCPFileIdentity.digest(bytes))
        await reopened.save(file, staging: input, url: input.url, receipt: receipt, format: "file")
        let target = try AttachmentStaging(name: "fixture.txt", boundary: .exact(4), readable: false)
        let hit = await a.restore(file, to: target, formats: ["file"])
        precondition(hit?.sha256 == receipt.sha256)
        let result = try target.readBoundedCopy(at: target.url, confirmedBytes: 4, maximum: 16)
        precondition(result == bytes)
        let wrong = try AttachmentStaging(name: "fixture.txt", boundary: .exact(5), readable: false)
        let mismatch = await a.restore(file, to: wrong, formats: ["file"])
        precondition(mismatch == nil && wrong.currentBytes == 0)

        // A same-size overwrite must not pass just because the receipt is intact.
        let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let entries = try FileManager.default.contentsOfDirectory(at: directories[0], includingPropertiesForKeys: nil)
        for entry in entries where MediaCacheIndex.validSlot(entry.lastPathComponent) {
            try Data([4, 3, 2, 1]).write(to: entry.appendingPathComponent("payload"))
        }
        let corrupted = try AttachmentStaging(name: "fixture.txt", boundary: .exact(4), readable: false)
        let invalid = await reopened.restore(file, to: corrupted, formats: ["file"])
        precondition(invalid == nil && corrupted.currentBytes == 0)
        let corruptVoice = await reopened.load(slot, format: "voice", maximum: 16)
        precondition(corruptVoice == nil)
        await reopened.save(slot, data: bytes, format: "voice")
        await reopened.remove(account: "first", message: key)
        let recalled = await a.load(slot, format: "voice", maximum: 16)
        precondition(recalled == nil)
        let other = AccountMediaCache.Slot(account: "second", key: key, variant: "wave", packet: packet)
        await a.save(other, data: bytes, format: "voice")
        await reopened.save(slot, data: bytes, format: "voice")
        let cleared = await reopened.clear(account: "first")
        let retained = await a.load(other, format: "voice", maximum: 16)
        let removed = await a.load(slot, format: "voice", maximum: 16)
        precondition(cleared && retained == bytes && removed == nil)
    }

    private static func checkCacheRecency() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        func slot(_ n: UInt8) -> AccountMediaCache.Slot {
            .init(account: "recency", key: .init(threadID: "fixture", serverOrLocalID: String(n)),
                  variant: "voice", packet: Data([1]))
        }
        func modified(_ path: URL) throws -> Date {
            try manager.attributesOfItem(atPath: path.path)[.modificationDate] as! Date
        }
        let initial = AccountMediaCache(root: root, entryLimit: 2)
        await initial.save(slot(1), data: Data([1]), format: "voice")
        await initial.save(slot(2), data: Data([2]), format: "voice")
        let account = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first!
        let items = try manager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)
            .filter { MediaCacheIndex.validSlot($0.lastPathComponent) }
        let indexDirectory = account.appendingPathComponent(MediaCacheIndex.directoryName, isDirectory: true)
        let initialIndex = try MediaCacheIndex(directory: indexDirectory).entries()
        precondition(initialIndex.count == 2 && initialIndex.allSatisfy { $0.bytes == 1 })
        // Simulate the cache from a version that had filesystem markers only.
        try manager.removeItem(at: indexDirectory)
        let oldest = try items.first { try Data(contentsOf: $0.appendingPathComponent("payload")) == Data([1]) }!
        let newer = try items.first { try Data(contentsOf: $0.appendingPathComponent("payload")) == Data([2]) }!
        let receipt = oldest.appendingPathComponent("receipt")
        let payload = oldest.appendingPathComponent("payload")
        let marker = oldest.appendingPathComponent("access")
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-172800)], ofItemAtPath: receipt.path)
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-86400)],
                                  ofItemAtPath: newer.appendingPathComponent("receipt").path)
        try Data().write(to: marker)
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: marker.path)
        let oldMarker = try modified(marker)
        let originalReceipt = try modified(receipt)
        let originalPayload = try modified(payload)
        let restored = AccountMediaCache(root: root, entryLimit: 2)
        let hit = await restored.load(slot(1), format: "voice", maximum: 8)
        let records = try MediaCacheIndex(directory: indexDirectory).entries()
        let recent = records.first { $0.slot == oldest.lastPathComponent }!
        let keptMarker = try modified(marker)
        precondition(hit == Data([1]) && keptMarker == oldMarker && recent.accessed > oldMarker)
        let receiptAfter = try modified(receipt)
        let payloadAfter = try modified(payload)
        precondition(receiptAfter == originalReceipt && payloadAfter == originalPayload,
                     "cache hits never modify the media or authenticated receipt")

        let wrongFormat = await restored.load(slot(1), format: "wrong", maximum: 8)
        let afterFailedRead = try MediaCacheIndex(directory: indexDirectory).entries()
        precondition(wrongFormat == nil && afterFailedRead.first { $0.slot == recent.slot }?.accessed == recent.accessed)

        let another = AccountMediaCache(root: root, entryLimit: 2)
        await another.save(slot(3), data: Data([3]), format: "voice")
        precondition(manager.fileExists(atPath: oldest.path) && !manager.fileExists(atPath: newer.path),
                     "keep a recently read entry over a more recently written but unused entry")
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-AccountMediaCache.maxAge - 60)],
                                  ofItemAtPath: receipt.path)
        let expired = await another.load(slot(1), format: "voice", maximum: 8)
        precondition(expired == nil, "access recency cannot extend the verification age")
        await another.save(slot(4), data: Data([4]), format: "voice")
        precondition(!manager.fileExists(atPath: oldest.path))
        let corruptIndex = indexDirectory.appendingPathComponent("media.sqlite3")
        try Data(repeating: 0x77, count: 4096).write(to: corruptIndex, options: .atomic)
        let afterCorruption = await another.load(slot(4), format: "voice", maximum: 8)
        let rebuilt = try MediaCacheIndex(directory: indexDirectory).entries()
        precondition(afterCorruption == Data([4]) && rebuilt.count == 2)
        let current = try manager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)
            .filter { MediaCacheIndex.validSlot($0.lastPathComponent) }
        let missing = current.first { (try? Data(contentsOf: $0.appendingPathComponent("payload"))) == Data([4]) }!
        try manager.removeItem(at: missing.appendingPathComponent("payload"))
        let ghost = await another.hasCopy(slot(4), format: "voice")
        precondition(!ghost)
        await another.save(slot(5), data: Data([5]), format: "voice")
        let finalIndex = try MediaCacheIndex(directory: indexDirectory).entries()
        precondition(!finalIndex.contains { $0.slot == missing.lastPathComponent } && finalIndex.count == 2)
        precondition(!manager.fileExists(atPath: missing.path))
    }

    private static func checkVisibleHistory(policy: MediaDownloadPolicy, packet: Data, photo: ChatMessage,
                                            originalPhoto: ChatMessage, video: ChatMessage, voice: ChatMessage,
                                            sticker: ChatMessage, arrival: AutomaticMediaItem, preview: AutomaticMediaItem) {
        let viewport = CGSize(width: 320, height: 480)
        precondition(!AutomaticMediaItem.visibleEnough(CGRect(x: 0, y: 470, width: 70, height: 100), in: viewport))
        precondition(!AutomaticMediaItem.visibleEnough(CGRect(x: 400, y: 10, width: 70, height: 100), in: viewport))
        precondition(AutomaticMediaItem.visibleEnough(CGRect(x: 0, y: 400, width: 70, height: 100), in: viewport))
        precondition(AutomaticMediaItem.visibleEnough(CGRect(x: 0, y: -50, width: 70, height: 900), in: viewport))

        func history(_ row: ChatMessage, with policy: MediaDownloadPolicy, poster: Bool = false,
                     previewsOnly: Bool = false) -> [AutomaticMediaItem] {
            AutomaticMediaItem.plans(row, policy: policy, trigger: .visibleHistory, previewsOnly: previewsOnly, originalBytes: {
                preconditionFailure("historical prefetch must not resolve the original")
            }, reservation: { kind, bytes in
                precondition(bytes == packet)
                if kind == "video_poster" && !poster { return nil }
                return kind == "standard" ? policy.limitBytes + 1 : 72
            })
        }
        precondition(history(photo, with: policy).map(\.slot.kind) == [.preview(.thumbnail)])
        precondition(history(photo, with: policy).first == preview)
        precondition(history(originalPhoto, with: policy).isEmpty)
        precondition(history(photo.redacted(), with: policy).isEmpty && history(photo, with: .init(mode: .off)).isEmpty)
        let sent = ChatMessage(id: photo.id, threadID: photo.threadID, body: photo.body, outgoing: true,
                               timestamp: photo.timestamp, attachedImage: photo.attachedImage)
        precondition(history(sent, with: policy).first == preview)
        precondition(AutomaticMediaItem.plans(sent, policy: policy, originalBytes: { 10 }).isEmpty)
        guard let movie = video.attachedVideo
        else { preconditionFailure("fixture") }
        precondition(history(video, with: policy).isEmpty)
        precondition(history(video, with: policy, poster: true, previewsOnly: true).map(\.offer) ==
                     [.moviePoster(movie, bytes: 72)])
        precondition(history(video, with: policy, previewsOnly: true).isEmpty)
        precondition(history(voice, with: policy, previewsOnly: true).isEmpty)
        var originalVideo = video
        originalVideo.attachedVideo = .init(seconds: movie.seconds, copies: movie.copies.filter { $0.kind == .original },
                                            protectedPacket: packet)
        precondition(AutomaticMediaItem.supportsVisibleHistory(originalVideo) && history(originalVideo, with: policy).isEmpty)
        precondition(history(originalVideo, with: policy, poster: true).first?.slot.kind == .moviePoster)
        let file = ChatMessage(id: arrival.key.serverOrLocalID, threadID: arrival.key.threadID, body: "文件", outgoing: false,
                               timestamp: 1, attachedFile: .init(name: "file.txt", byteCount: 8, protectedPacket: packet))
        precondition(!AutomaticMediaItem.supportsVisibleHistory(file) && history(file, with: policy).isEmpty)
        precondition(history(voice, with: policy).isEmpty)
        guard case .sticker = history(sticker, with: policy).first?.offer else { preconditionFailure("playable media") }

        let first = UUID(), second = UUID()
        var queue = AutomaticMediaQueue()
        queue.enqueue(preview, visibleReader: first)
        queue.enqueue(preview, visibleReader: second)
        queue.enqueue(arrival, visibleReader: nil)
        precondition(queue.items == [arrival, preview])
        queue.removeVisible(reader: second)
        precondition(queue.items == [arrival, preview])
        queue.removeVisible(reader: first)
        precondition(queue.items == [arrival])
        queue.enqueue(preview, visibleReader: first)
        queue.enqueue(preview, visibleReader: nil) // A live arrival supersedes the viewport lifetime.
        queue.removeVisible(reader: first)
        precondition(queue.items == [arrival, preview])
        precondition(queue.takeFirst() == arrival && queue.takeFirst() == preview)
        queue.enqueue(preview, visibleReader: first)
        precondition(queue.first == nil, "scrolling back must not repeat an attempt")
        queue = .init()

        for id in 1...MediaDownloadPolicy.maxQueued {
            queue.enqueue(.init(key: .init(threadID: "older", serverOrLocalID: String(id)), offer: preview.offer),
                          visibleReader: first)
        }
        precondition(!queue.hasRoom(for: first) && queue.hasRoom(for: nil))
        queue.enqueue(arrival, visibleReader: nil)
        precondition(queue.count == MediaDownloadPolicy.maxQueued && queue.first == arrival)
        queue.retain { $0.key.threadID != "older" }
        precondition(queue.items == [arrival]) // Invalidated/withdrawn work never reaches the driver.
        queue.clearPending()
        for id in 1...AutomaticMediaQueue.maxHistoryAttempts {
            queue.enqueue(.init(key: .init(threadID: "older", serverOrLocalID: String(id)), offer: preview.offer),
                          visibleReader: first)
            precondition(queue.takeFirst() != nil)
        }
        precondition(queue.hasRoom(for: first), "a bounded dedup ledger must not stop later rows")
        let next = AutomaticMediaItem(key: .init(threadID: "recent", serverOrLocalID: "9999"), offer: preview.offer)
        queue.enqueue(next, visibleReader: first)
        precondition(queue.takeFirst() == next)
        queue.enqueue(next, visibleReader: first)
        precondition(queue.first == nil, "a recent attempt must still be deduplicated")
    }

    private static func checkActivity(file: AutomaticMediaItem, preview: AutomaticMediaItem,
                                      original: AutomaticMediaItem, voice: AutomaticMediaItem) throws {
        var activity = AutomaticMediaActivity()
        guard case .file(let offer) = file.offer else { preconditionFailure("file offer") }
        let disk = try AttachmentStaging(file: offer)
        let source = FileHandle(fileDescriptor: disk.descriptor, closeOnDealloc: false)

        activity.begin(file)
        precondition(activity.active?.phase == .receiving(bytes: 0, total: 12))
        precondition(activity.rows(for: voice.key).isEmpty)
        try source.write(contentsOf: Data(count: 4))
        activity.report(disk.currentBytes, for: file)
        activity.report(3, for: file)
        activity.report(12, for: original)
        activity.report(13, for: file)
        precondition(activity.active?.phase == .receiving(bytes: 4, total: 12))
        try source.write(contentsOf: Data(count: 8))
        activity.report(disk.currentBytes, for: file)
        precondition(activity.active?.phase == .verifying)
        activity.finish(file, failed: true)
        precondition(activity.active == nil && activity.rows(for: file.key).map(\.phase) == [.unavailable])
        activity.clearIssue(file.slot)
        precondition(activity.issues.isEmpty)

        activity.begin(preview)
        activity.report(preview.offer.bytes, for: preview)
        precondition(activity.active?.phase == .fetching, "a reservation is not an exact length")
        activity.finish(preview, failed: true)
        activity.skipForConnectionLimit(original)
        precondition(activity.rows(for: original.key).map(\.phase) == [.connectionLimit, .unavailable])
        activity.clearIssue(original.slot)
        precondition(activity.rows(for: original.key).map(\.id) == [preview.slot])
        activity.begin(original)
        precondition(activity.retain { $0.key != original.key }, "recall cancels the active source")
        activity.report(original.offer.bytes, for: original)
        activity.finish(original, failed: true)
        precondition(activity.active == nil && activity.issues.isEmpty, "late result after recall")
        activity.begin(voice)
        activity.finish(voice, failed: false)
        precondition(activity.active == nil && activity.issues.isEmpty, "cancellation is not failure")

        for i in 32...(32 + MediaDownloadPolicy.maxQueued) {
            let key = MessageKey(threadID: "peer", serverOrLocalID: String(i))
            let another = AutomaticMediaItem(key: key, offer: .file(offer))
            activity.skipForConnectionLimit(another)
        }
        precondition(activity.issues.count == MediaDownloadPolicy.maxQueued)
        precondition(activity.issues.last?.id.key.serverOrLocalID == "33")
        activity = .init() // New account, foreground session or policy.
        precondition(activity.issues.isEmpty && activity.active == nil)
    }
}
