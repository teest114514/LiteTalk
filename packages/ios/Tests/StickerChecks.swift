import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class StickerDisk: InboxPersistence {
    var bytes: Data?
    var denyWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class StickerDriver: StickerSubmissionDriver {
    let account: String
    let disk: StickerDisk
    var calls = 0
    var failReceipt = false

    init(account: String, disk: StickerDisk) { self.account = account; self.disk = disk }

    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let pending = snapshot.messages.first { $0.delivery == intent.delivery }
        precondition(intent.delivery.phase == .submitting && intent.delivery.recipient == intent.confirmedRecipient)
        precondition(pending?.attachedSticker?.digest == intent.sticker.id)
        precondition(pending?.attachedSticker?.protectedPacket == nil)
        precondition(disk.bytes!.range(of: Data(intent.sticker.original.base64EncodedString().prefix(128).utf8)) == nil)
        if failReceipt { disk.denyWrites = true }
        return .accepted("83")
    }
}

@MainActor
@main
private enum StickerChecks {
    static func main() async throws {
        let classes: [StickerDownloadIssue] = [.noSource, .download, .integrity, .format]
        precondition(classes.map(\.rawValue) == [1, 2, 3, 4] && Set(classes.map(\.title)).count == 4)
        precondition(StickerDownloadIssue.strongest(.integrity, .noSource) == .integrity &&
                     StickerDownloadIssue.strongest(.download, .format) == .format)
        precondition(StickerDownloadIssue.classify(StickerIssue.unsupported) == .format)
        let retryable: [StickerDownloadIssue] = [.busy, .timeout]
        precondition(retryable.map(\.rawValue) == [8, 9] && Set(retryable.map(\.title)).count == 2)
        precondition(retryable.allSatisfy(\.shouldRetry) && !StickerDownloadIssue.expired.shouldRetry)
        precondition(StickerDownloadIssue.strongest(.timeout, .format) == .format)
        precondition(StickerDownloadIssue.strongest(.download, .busy) == .busy)
        if CommandLine.arguments.contains("--diagnostics-only") {
            let attempt = DownloadDiagnostic.Attempt.decode([
                1, 7, 2, 1, 200, 0, 13, 0,
                1, 8, 16, 1, 0, 0, 18, 0,
                2, 6, 10, 2, 0, 0, 7, 0,
                4, 3, 12, 3, 0, 0, 15, 0,
                1, 2, 25, 4, 0, 0, 81, 0,
                200, 7, 2, 1, 200, 0, 0, 0,
                1, 7, 2, 1, 255, 255, 0, 0,
                3, 3, 2, 1, 200, 0, 0, 0
            ])
            precondition(attempt.count == 5 && attempt[0].http == 200 && attempt[1].outcome == "body_read_failed")
            let failure = StickerReadFailure(issue: .download, attempts: attempt)
            let events = DownloadDiagnostic(.sticker, error: failure).report
            precondition(events.contains("download diagnostic v2") && events.contains("stage=http_headers result=ok request=1 elapsed_ms=13 http=200"))
            precondition(events.contains("source=sticker_http stage=http_body result=body_read_failed request=1"))
            precondition(events.contains("source=sticker_encrypted stage=tls result=certificate_rejected"))
            precondition(events.contains("source=preview_http stage=dns result=lookup_failed"))
            precondition(events.contains("stage=route result=http_fallback request=4 elapsed_ms=81"))
            let privatePayload = "https://private.test/?token=secret"
            let report = DownloadDiagnostic(.file, error: DownloadDiagnostic.Failure.bridge(privatePayload)).report
            precondition(report.contains("result=invalidReply") && !report.contains(privatePayload))
            let key = MessageKey(threadID: "wxid_private", serverOrLocalID: "18945678")
            let subject: LocalDownloadTask.Subject = .media(.init(key: key, kind: .file))
            var log = LocalDownloadJournal()
            let token = log.begin(subject, size: nil)!
            log.annotate(token, .init(.file, .request, .timeout))
            log.finish(token, outcome: .unavailable)
            precondition(log.recentRows.first?.diagnostic?.failure.code == .timeout)
            let fallback = DownloadDiagnostic(task: log.recentRows[0]).report
            precondition(!fallback.contains(key.threadID) && !fallback.contains(key.serverOrLocalID))
            print("download diagnostics: HTTP allowlist, bounded codes, redaction and journal passed")
            return
        }
        let demo = DemoStore(source: FixturePacketSource(), disk: StickerDisk())
        demo.refresh()
        let example = MessageKey(threadID: "demo_notes", serverOrLocalID: "1016")
        let sticker = try OutgoingSticker(try demo.demoSticker(for: example))
        precondition(sticker.frames.images.count == 8 && abs(sticker.frames.duration - 0.88) < 0.02)
        let original = try await StickerFrames.presentation(sticker.original, maxDisplayEdge: 64)
        precondition(original.images.count == 8 && original.images.allSatisfy { $0.width == 64 && $0.height == 64 })
        precondition(original.cycles == nil && original.frameIndex(at: original.duration + 0.02) == 0)
        let webp = try Data(contentsOf: URL(fileURLWithPath: "../native-client-rust/crates/wechat-media/tests/fixtures/two-frame.webp"))
        let webpFrames = try await StickerFrames.presentation(webp)
        precondition(StickerFrames.isWebP(webp) && webpFrames.images.count == 2 &&
                     webpFrames.ends[0] < webpFrames.ends[1])
        precondition((try? StickerFrames.decode(webp, onlyGIF: true)) == nil)
        for count in [61, 121] {
            let data = NSMutableData()
            let frame = sticker.frames.images[0]
            let output = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, count, nil)!
            for _ in 0..<count { CGImageDestinationAddImage(output, frame, nil) }
            precondition(CGImageDestinationFinalize(output))
            let received = data as Data
            precondition((try? OutgoingSticker(received)) == nil)
            let presented = try await StickerFrames.presentation(received, maxDisplayEdge: 64)
            precondition(presented.images.count == (count == 61 ? 61 : 1))
            precondition(presented.images.allSatisfy { max($0.width, $0.height) <= 64 })
        }
        let finite = StickerFrames(images: webpFrames.images, ends: [0.10, 0.35], cycles: 2)
        precondition(finite.frameIndex(at: 0.05) == 0 && finite.frameIndex(at: 0.20) == 1 &&
                     finite.frameIndex(at: 0.38) == 0 && finite.frameIndex(at: 0.90) == 1)
        let another = try OutgoingSticker.builtin(1)
        precondition(sticker.id != another.id)
        precondition((try? OutgoingSticker(sticker.original.dropLast())) == nil)
        precondition((try? demo.demoSticker(for: .init(threadID: "elsewhere", serverOrLocalID: "1016"))) == nil)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-stickers-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cache = VerifiedStickerCache(root: tmp.appendingPathComponent("a"))
        let other = VerifiedStickerCache(root: tmp.appendingPathComponent("b"))
        let key = MessageKey(threadID: "test_thread", serverOrLocalID: "42")
        let length = UInt64(sticker.original.count)
        precondition((try? cache.save(sticker.original, key: key, digest: another.id, length: length)) == nil)
        precondition((try? cache.save(sticker.original, key: key, digest: sticker.id, length: length + 1)) == nil)
        try cache.save(sticker.original, key: key, digest: sticker.id, length: length)
        let reopenedCache = VerifiedStickerCache(root: cache.root)
        precondition(reopenedCache.load(key, digest: sticker.id, length: length) == sticker.original)
        precondition(other.load(key, digest: sticker.id, length: length) == nil)
        precondition(cache.load(.init(threadID: "elsewhere", serverOrLocalID: "42"), digest: sticker.id, length: length) == nil)
        precondition(cache.load(key, digest: another.id, length: length) == nil)
        precondition(cache.load(key, digest: sticker.id, length: length + 1) == nil)
        precondition(cache.load(key, digest: sticker.id, length: length, now: .now.addingTimeInterval(VerifiedStickerCache.maxAge + 2)) == nil)
        try cache.remove(key)
        precondition(cache.load(key, digest: sticker.id, length: length) == nil)
        precondition(StickerDownloadIssue.strongest(.addressNotApproved, .integrity) == .integrity &&
                     StickerDownloadIssue.strongest(.expired, .noSource) == .expired)

        let stage = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("test-sticker-" + UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: stage) }
        try another.original.write(to: stage)
        let imported = try OutgoingSticker.read(stage)
        precondition(imported.original == another.original)

        let disk = StickerDisk()
        let store = DemoStore(liveAccount: "sticker_fixture", disk: disk)
        let attached = AttachedSticker(digest: sticker.id, protectedPacket: Data([1, 2]))
        let thumbnail = AttachedSticker(digest: nil, protectedPacket: nil,
                                        hasThumbnail: true, thumbnailOnlyPacket: Data([8, 9]))
        let dual = AttachedSticker(digest: sticker.id, protectedPacket: Data([1, 2]), hasThumbnail: true)
        precondition(thumbnail.isValid && thumbnail.hasRenderableSource && thumbnail.protectedPacket == nil)
        precondition(dual.enriches(attached) && dual.thumbnailPacket == dual.protectedPacket && dual.packetBytes == 2)
        precondition(!attached.enriches(dual) && !dual.enriches(thumbnail), "replays cannot remove or replace verified source evidence")
        let thumbRow = ChatMessage(id: "80", threadID: "peer", body: "表情", outgoing: false, timestamp: 20,
                                   attachedSticker: thumbnail)
        let thumbs = AutomaticMediaItem.plans(thumbRow, policy: .init(mode: .wifi), trigger: .visibleHistory,
                                               originalBytes: { nil }) { kind, packet in
            precondition(kind == "sticker_thumbnail" && packet == Data([8, 9]))
            return 96
        }
        precondition(thumbs.map(\.slot.kind) == [.stickerThumbnail])
        precondition(!AutomaticMediaCopy.sticker(sticker.original).matches(thumbs[0].offer))
        let received = ChatMessage(id: "81", threadID: "peer", body: "表情", outgoing: false,
                                   timestamp: 1_700_000_000, attachedSticker: attached)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [received], deferred: [])
        }
        precondition(store.sticker(for: received.key) == attached && store.quoteOriginal(received.key) == nil)
        precondition(DemoStore(liveAccount: "other", disk: disk).sticker(for: received.key) == nil)
        let driver = StickerDriver(account: "sticker_fixture", disk: disk)
        let foreign = StickerDriver(account: "foreign", disk: disk)
        let wrong = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "other", using: driver)
        let notOwner = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: foreign)
        precondition(!wrong && !notOwner && driver.calls == 0 && foreign.calls == 0)
        disk.denyWrites = true
        let blocked = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!blocked && driver.calls == 0)
        disk.denyWrites = false
        let sent = await store.sendSticker(sticker, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)
        let canonical = ChatMessage(id: "83", threadID: "peer", body: "表情", outgoing: true,
                                    timestamp: 1_700_000_003, attachedSticker: attached)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [], recalls: [received.key])
        }
        precondition(store.history("peer").filter(\.isLocal).isEmpty)
        precondition(store.sticker(for: received.key) == nil)

        driver.failReceipt = true
        let unknown = await store.sendSticker(another, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!unknown && driver.calls == 2)
        disk.denyWrites = false
        let reopened = DemoStore(liveAccount: "sticker_fixture", disk: disk)
        let unresolved = reopened.history("peer").first { $0.isLocal }!
        precondition(reopened.displayPhase(unresolved) == .needsReview)
        let replay = await reopened.submitText(unresolved.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)
        print("Sticker checks passed: animation intervals, GIF input, account and recipient isolation, outbox and recall.")
    }
}
