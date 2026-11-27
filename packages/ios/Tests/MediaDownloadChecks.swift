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
    static func main() throws {
        let unit = MediaDownloadPolicy.mib
        let wifi = MediaDownloadPolicy(mode: .wifi, limitBytes: unit)
        let all = MediaDownloadPolicy(mode: .any, limitBytes: unit)
        let home = MediaDownloadNetwork(available: true, wifi: true)
        let cellular = MediaDownloadNetwork(available: true, cellular: true, expensive: true)
        let hotspot = MediaDownloadNetwork(available: true, wifi: true, expensive: true)
        let lowData = MediaDownloadNetwork(available: true, wifi: true, constrained: true)
        precondition(!MediaDownloadPolicy().allows(home, foreground: true))
        precondition(wifi.allows(home, foreground: true) && !wifi.allows(home, foreground: false))
        precondition(!wifi.allows(cellular, foreground: true) && !wifi.allows(hotspot, foreground: true))
        precondition(all.allows(cellular, foreground: true) && !all.allows(lowData, foreground: true))
        precondition(!all.allows(.init(), foreground: true))
        precondition(!wifi.admits(nil) && !wifi.admits(0) && wifi.admits(unit) && !wifi.admits(unit + 1))

        let disk = SettingsDisk()
        let store = DemoStore(liveAccount: "account", disk: disk)
        precondition(store.mediaDownloadPolicy.mode == .off && store.saveMediaDownloadPolicy(wifi))
        disk.rejectsWrites = true
        precondition(!store.saveMediaDownloadPolicy(all) && store.mediaDownloadPolicy == wifi)
        disk.rejectsWrites = false
        precondition(DemoStore(liveAccount: "account", disk: disk).mediaDownloadPolicy == wifi)
        precondition(DemoStore(liveAccount: "other", disk: disk).mediaDownloadPolicy.mode == .off)
        precondition(!store.saveMediaDownloadPolicy(.init(mode: .any, limitBytes: UInt64.max)))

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
            precondition(kind == "sticker")
            return 8
        }.first!
        cache.insert(stickerItem, copy: .sticker(Data(count: 7)))
        precondition(!cache.entries.contains { $0.item.key == stickerItem.key })

        try checkActivity(file: item(16, bytes: 12)!, preview: two[0], original: two[1], voice: voiceItem)
        print("Media download checks passed: staged progress, per-variant status, bounded issue list, account settings and cache.")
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
