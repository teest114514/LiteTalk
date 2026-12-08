import AVFoundation
import CryptoKit
import Foundation
import ImageIO

private final class MovieDisk: InboxPersistence {
    var bytes: Data?
    var denyWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class MovieDriver: VideoSubmissionDriver {
    let account: String
    let disk: MovieDisk
    var calls = 0
    var failReceipt = false
    var respond: ((VideoSubmission, Int) async -> TextSubmissionOutcome)?

    init(account: String, disk: MovieDisk) {
        self.account = account
        self.disk = disk
    }

    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let pending = snapshot.messages.first { $0.delivery == intent.delivery }
        precondition(intent.delivery.phase == .submitting && intent.delivery.recipient == intent.confirmedRecipient)
        precondition(pending?.attachedVideo?.seconds == intent.video.seconds)
        precondition(pending?.attachedVideo?.protectedPacket == nil && pending?.attachedVideo?.copies == [])
        precondition(pending?.attachedVideo?.originalSource == intent.video.summary.originalSource)
        if let original = intent.video.original {
            precondition(disk.bytes!.range(of: Data(original.staging.url.path.utf8)) == nil)
        }
        precondition(disk.bytes!.range(of: Data(intent.video.movie.base64EncodedString().prefix(128).utf8)) == nil)
        if failReceipt { disk.denyWrites = true }
        if let respond { return await respond(intent, calls) }
        return .accepted("83")
    }
}

@MainActor
@main
private enum VideoChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--retry-only") {
            try await checkRetry()
            return
        }
        let demo = DemoStore(source: FixturePacketSource(), disk: MovieDisk())
        demo.refresh()
        let example = MessageKey(threadID: "demo_notes", serverOrLocalID: "1014")
        let movie = try demo.demoVideo(for: example, copy: .standard)
        precondition(movie.count == 1774 && demo.video(for: example)?.copies.first?.byteCount == 1774)
        precondition((try? demo.demoVideo(for: example, copy: .original)) == nil)
        let elsewhere = MessageKey(threadID: "demo_lin", serverOrLocalID: "1014")
        precondition((try? demo.demoVideo(for: elsewhere, copy: .standard)) == nil)
        try await checkVerifiedStaging(movie)
        if CommandLine.arguments.contains("--download-only") { return }
        try await checkCachedVariantUpgrade()
        try await checkOriginalDraft(movie, in: demo)

        let payload = try await mediaConversion(movie)
        if let audioFixture = CommandLine.arguments.dropFirst().first {
            let url = URL(fileURLWithPath: audioFixture)
            let withAudio = try await PickedVideo.importMovie(url)
            let reencoded = try PrivateClip()
            try reencoded.write(withAudio.payload.movie)
            let audio = try await reencoded.asset.loadTracks(withMediaType: .audio)
            precondition(audio.count == 1, "transcoding must retain the selected movie's audio")
        }
        let disk = MovieDisk()
        let store = DemoStore(liveAccount: "movie_fixture", disk: disk)
        let video = AttachedVideo(seconds: 4, copies: [.init(kind: .standard, byteCount: 32)], protectedPacket: Data([1, 2]))
        let received = ChatMessage(id: "81", threadID: "peer", body: "视频", outgoing: false,
                                   timestamp: 1_700_000_000, attachedVideo: video)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [received], deferred: [])
        }
        precondition(store.video(for: received.key) == video)
        precondition(store.quoteOriginal(received.key) == nil)
        precondition(DemoStore(liveAccount: "other", disk: disk).video(for: received.key) == nil)

        let driver = MovieDriver(account: "movie_fixture", disk: disk)
        let wrong = await store.sendVideo(payload, to: "peer", confirmedRecipient: "other", using: driver)
        precondition(!wrong && driver.calls == 0)
        disk.denyWrites = true
        let blocked = await store.sendVideo(payload, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!blocked && driver.calls == 0)
        disk.denyWrites = false
        let sent = await store.sendVideo(payload, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)
        let canonical = ChatMessage(id: "83", threadID: "peer", body: "视频", outgoing: true,
                                    timestamp: 1_700_000_002, attachedVideo: video)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [], recalls: [received.key])
        }
        precondition(store.video(for: received.key) == nil)
        precondition(store.history("peer").filter(\.isLocal).isEmpty)
        driver.failReceipt = true
        let interrupted = await store.sendVideo(payload, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!interrupted && driver.calls == 2)
        disk.denyWrites = false
        let reopened = DemoStore(liveAccount: "movie_fixture", disk: disk)
        let row = reopened.history("peer").first { $0.isLocal }!
        precondition(reopened.displayPhase(row) == .needsReview)
        let replay = await reopened.submitText(row.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)
        let offline = await demo.sendVideo(payload, to: "demo_lin", confirmedRecipient: "demo_lin", using: FixtureTextDriver())
        precondition(offline && demo.history("demo_lin").contains { demo.displayPhase($0) == .simulated })
        print("Video checks passed: conversion, verified staging, single and batch send, ordered receipts and interruption.")
    }

    private static func checkRetry() async throws {
        let disk = MovieDisk()
        let account = "movie_fixture", peer = "video_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "81", threadID: peer, body: "fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }

        let demo = DemoStore(source: FixturePacketSource(), disk: MovieDisk())
        demo.refresh()
        let movie = try demo.demoVideo(for: .init(threadID: "demo_notes", serverOrLocalID: "1014"), copy: .standard)
        let originalClip = try PrivateClip()
        try originalClip.write(movie)
        // The Files path already has a protected copy; Photos gets a new one.
        let staged = try DiskOutgoingFile.stage(originalClip.url, name: "source.mp4", minimum: 1)
        let normal = try await PickedVideo.importStagedMovie(staged)
        let fromProvider = try await PickedVideo.importMovie(originalClip.url)
        let original = try await PickedOriginalVideo.prepare(originalClip.url).selection.payload
        let changedClip = try PrivateClip()
        try changedClip.write(movie + Data([0, 0, 0, 8, 0x66, 0x72, 0x65, 0x65])) // A legal empty MP4 free box.
        let otherSource = try await PickedVideo.importMovie(changedClip.url).payload
        precondition(fromProvider.payload.retryFingerprint == normal.payload.retryFingerprint &&
                     normal.payload.retryFingerprint != nil && otherSource.summary == normal.payload.summary)
        precondition(normal.payload.summary.isValid && normal.payload.original == nil)

        let driver = MovieDriver(account: account, disk: disk)
        driver.respond = { _, _ in .rejected }
        let initialBatch = await store.sendVideoBatch(.init([normal])!, to: peer, confirmedRecipient: peer,
                                                      using: driver, permits: { true })
        precondition(initialBatch == .stopped(confirmed: 0, total: 1, reason: .rejected))
        let first = store.snapshot.messages.last!
        let review = store.failedVideoRetry(first.key)!
        precondition(store.localSendTasks().contains { $0.key == first.key && $0.mediaKind == "video" })
        var legacy = review.original
        legacy.manualVideoFingerprint = nil
        precondition(legacy.validates(message: first, in: account) && legacy.failedManualVideoFingerprint(first) == nil)
        var automated = review.original
        automated.mcpVideoFingerprint = String(repeating: "a", count: 64)
        precondition(automated.failedManualVideoFingerprint(first) == nil && !automated.validates(message: first, in: account))
        precondition(review.matches(fromProvider.payload) && !review.matches(otherSource) && !review.matches(original))

        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.failedVideoRetry(first.key) == review)
        driver.respond = { intent, _ in
            precondition(reopened.ownsVideoRetry(intent, reviewed: review))
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let parent = saved.messages.first { $0.key == first.key }!
            precondition(parent.delivery?.phase == .rejected && parent.delivery?.retryOperation == intent.delivery.operation &&
                         intent.delivery.operation != review.original.operation)
            return .needsReview
        }
        let wrong = await reopened.submitReviewedVideoRetry(review, selected: otherSource, confirmedRecipient: peer,
                                                            permitted: { true }, using: driver)
        let wrongQuality = await reopened.submitReviewedVideoRetry(review, selected: original, confirmedRecipient: peer,
                                                                   permitted: { true }, using: driver)
        let otherPeer = await reopened.submitReviewedVideoRetry(review, selected: fromProvider.payload, confirmedRecipient: "other",
                                                                permitted: { true }, using: driver)
        let noLease = await reopened.submitReviewedVideoRetry(review, selected: fromProvider.payload, confirmedRecipient: peer,
                                                              permitted: { false }, using: driver)
        precondition([wrong, wrongQuality, otherPeer, noLease].allSatisfy { $0 == .noLongerEligible } && driver.calls == 1)
        let oldDisk = disk.bytes
        disk.denyWrites = true
        let blocked = await reopened.submitReviewedVideoRetry(review, selected: fromProvider.payload, confirmedRecipient: peer,
                                                               permitted: { true }, using: driver)
        disk.denyWrites = false
        precondition(blocked == .storageUnavailable && driver.calls == 1 && disk.bytes == oldDisk)
        let attempted = await reopened.submitReviewedVideoRetry(review, selected: fromProvider.payload, confirmedRecipient: peer,
                                                                 permitted: { true }, using: driver)
        guard case .attempt(let uncertain, .needsReview) = attempted else { preconditionFailure("expected uncertain receipt") }
        let restored = DemoStore(liveAccount: account, disk: disk)
        precondition(driver.calls == 2 && restored.failedVideoRetry(review.key) == nil && restored.failedVideoRetry(uncertain) == nil)

        driver.respond = { _, _ in .notSubmitted }
        let diskVideo = await restored.sendVideo(original, to: peer, confirmedRecipient: peer, using: driver)
        precondition(diskVideo)
        let originalReview = restored.failedVideoRetry(restored.snapshot.messages.last!.key)!
        let reselected = try await PickedOriginalVideo.prepare(originalClip.url).selection.payload
        precondition(originalReview.matches(reselected) && !originalReview.matches(fromProvider.payload))
        driver.respond = { intent, _ in
            precondition(restored.ownsVideoRetry(intent, reviewed: originalReview))
            precondition(intent.video.summary.originalSource == original.summary.originalSource)
            return .accepted("83")
        }
        let sent = await restored.submitReviewedVideoRetry(originalReview, selected: reselected, confirmedRecipient: peer,
                                                            permitted: { true }, using: driver)
        guard case .attempt(let accepted, .accepted) = sent else { preconditionFailure("expected accepted original") }
        precondition(restored.failedVideoRetry(accepted) == nil && driver.calls == 4)
        print("Video retry checks passed: verified picker source, quality, atomic recipient binding, and no ambiguous replay.")
    }

    private static func mediaConversion(_ movie: Data) async throws -> OutgoingVideo {
        var clip: PrivateClip? = try PrivateClip()
        let container = clip!.url.deletingLastPathComponent()
        try clip!.write(movie)
        let source = clip!.asset
        precondition(source.referenceRestrictions == .forbidAll)
        let playable = try await source.load(.isPlayable)
        precondition(playable)
        let picked = try await PickedVideo.importMovie(clip!.url)
        let video = picked.payload
        precondition(video.seconds > 0 && video.seconds <= 2 && !video.movie.isEmpty)
        let poster = CGImageSourceCreateWithData(video.poster as CFData, nil)!
        let pixels = CGImageSourceCreateImageAtIndex(poster, 0, nil)!
        precondition(pixels.width <= 320 && pixels.height <= 320)
        clip = nil
        precondition(!FileManager.default.fileExists(atPath: container.path))
        return video
    }

    private static func checkVerifiedStaging(_ bytes: Data) async throws {
        func produce() throws -> StagedVideo {
            let copy = VideoCopy(kind: .original, byteCount: UInt64(bytes.count))
            let staging = try copy.makeStaging()
            precondition(!staging.ready)
            try staging.writeDemo(bytes)
            let checked = try StagedVideo(staging: staging, kind: .original, format: .mp4)
            precondition(!staging.ready && checked.ready)
            return checked
        }
        var staged: StagedVideo? = try produce()
        let path = staged!.url
        precondition(path.pathExtension == "mp4")
        let asset = staged!.asset
        precondition(asset.referenceRestrictions == .forbidAll)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        precondition(!tracks.isEmpty)
        staged = nil
        precondition(!FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
        let offer = VideoCopy(kind: .standard, byteCount: UInt64(bytes.count - 1))
        let bounded = try offer.makeStaging(allowStandardRepresentation: true)
        let handle = try FileHandle(forWritingTo: bounded.url)
        try handle.write(contentsOf: bytes)
        try handle.close()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let wrong = VideoFileReceipt(file: .init(byteCount: offer.byteCount, sha256: digest), format: .mp4)
        let receipt = VideoFileReceipt(file: .init(byteCount: UInt64(bytes.count), sha256: digest), format: .mp4)
        precondition((try? StagedVideo(staging: bounded, kind: .standard, receipt: wrong)) == nil)
        precondition((try? StagedVideo(staging: bounded, kind: .original, receipt: receipt)) == nil)
        let movie = try StagedVideo(staging: bounded, kind: .standard, receipt: receipt)
        precondition(movie.byteCount == UInt64(bytes.count) && movie.ready)
        let original = try VideoCopy(kind: .original, byteCount: UInt64(bytes.count))
            .makeStaging(allowStandardRepresentation: true)
        precondition(original.boundary == .exact(UInt64(bytes.count)))
        let tooLarge = VideoCopy(kind: .original, byteCount: AttachedVideo.maxReceiveBytes + 1)
        precondition((try? tooLarge.makeStaging()) == nil)
    }

    private static func checkCachedVariantUpgrade() async throws {
        func varint(_ value: UInt64) -> [UInt8] {
            var n = value
            var bytes: [UInt8] = []
            while n >= 128 { bytes.append(UInt8(n & 0x7f) | 0x80); n >>= 7 }
            return bytes + [UInt8(n)]
        }
        func bytes(_ field: UInt64, _ value: [UInt8]) -> [UInt8] { varint(field * 8 + 2) + varint(UInt64(value.count)) + value }
        func scalar(_ field: UInt64, _ value: UInt64) -> [UInt8] { varint(field * 8) + varint(value) }
        func wrapped(_ value: String) -> [UInt8] { bytes(1, Array(value.utf8)) }
        let xml = "<msg><videomsg playlength='2' cdnvideourl='normal' length='32' aeskey='01010101010101010101010101010101' cdnrawvideourl='raw' rawlength='\(AttachedVideo.maxReceiveBytes)' cdnrawvideoaeskey='01010101010101010101010101010101'/></msg>"
        var add = scalar(1, 1)
        add += bytes(2, wrapped("peer"))
        add += bytes(3, wrapped("movie_fixture"))
        add += scalar(4, 43)
        add += bytes(5, wrapped(xml))
        add += scalar(6, 0) + scalar(7, 0) + bytes(8, scalar(1, 0))
        add += scalar(9, 100) + scalar(12, 44)
        let page = try RustSync.reproject([.init(kind: 5, payload: add)], account: "movie_fixture")
        guard var oldRow = page.messages.first, let expanded = oldRow.attachedVideo, expanded.copies.count == 2 else {
            preconditionFailure("expected two copies including the bounded original")
        }
        oldRow.attachedVideo = .init(seconds: expanded.seconds, copies: [expanded.copies[0]], protectedPacket: Data(add))
        let disk = MovieDisk()
        let store = DemoStore(liveAccount: "movie_fixture", disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [oldRow], deferred: [])
        }
        store.enrichVideo(for: .init(threadID: "another", serverOrLocalID: oldRow.id))
        precondition(store.video(for: oldRow.key)?.copies.count == 1)
        store.enrichVideo(for: oldRow.key)
        precondition(store.video(for: oldRow.key) == expanded && store.snapshot.cursor == [1])
        precondition(DemoStore(liveAccount: "movie_fixture", disk: disk).video(for: oldRow.key) == expanded)
    }

    private static func checkOriginalDraft(_ bytes: Data, in demo: DemoStore) async throws {
        let provider = try PrivateClip()
        try provider.write(bytes)
        var chosen: PickedOriginalVideo? = try await PickedOriginalVideo.prepare(provider.url)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let staged = chosen!.selection.payload.original!.staging.url
        precondition(staged != provider.url)
        let privateBytes = try Data(contentsOf: staged)
        precondition(privateBytes == bytes && chosen!.selection.payload.summary.originalSource?.sha256 == sha)
        precondition(chosen!.selection.payload.movie.count <= OutgoingVideo.maxBytes)
        let disk = MovieDisk()
        let store = DemoStore(liveAccount: "movie_fixture", disk: disk)
        let seed = ChatMessage(id: "44", threadID: "peer", body: "fixture", outgoing: false, timestamp: 100)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [seed], deferred: [])
        }
        let driver = MovieDriver(account: "movie_fixture", disk: disk)
        let draft = chosen!.selection.payload
        let rejected = await demo.sendVideo(draft, to: "demo_lin", confirmedRecipient: "demo_lin", using: FixtureTextDriver())
        precondition(!rejected)
        let sent = await store.sendVideo(draft, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)
        let original = store.history("peer").first(where: { $0.isLocal })?.attachedVideo?.originalSource
        precondition(original?.bytes == UInt64(bytes.count) && original?.sha256 == sha)
        try await checkBatch(draft, demo: demo)
        chosen = nil
    }

    private static func checkBatch(_ original: OutgoingVideo, demo: DemoStore) async throws {
        let compressed = try (1...3).map { i in
            try PickedVideo(payload: .init(movie: original.movie, poster: original.poster, seconds: UInt32(i)))
        }
        let batch = ReviewedVideoBatch(compressed)!
        let order = [compressed[2].id, compressed[0].id, compressed[1].id]
        let reviewed = batch.reviewing(order)!
        precondition(reviewed.videos.map(\.id) == order)
        precondition(reviewed.playbackBytes == UInt64(3 * (original.movie.count + original.poster.count)))
        precondition(reviewed.originalBytes == 0 && !reviewed.original)
        precondition(batch.reviewing([UUID()]) == nil)
        precondition(batch.reviewing([order[0], order[0]]) == nil && batch.reviewing([]) == nil)
        precondition(ReviewedVideoBatch([compressed[0], PickedVideo(payload: original)]) == nil)
        precondition(ReviewedVideoBatch((0...ReviewedVideoBatch.limit).map { _ in PickedVideo(payload: compressed[0].payload) }) == nil)
        var oversized = Data(count: OutgoingVideo.maxBytes)
        oversized.replaceSubrange(4..<8, with: [0x66, 0x74, 0x79, 0x70])
        let maxCopy = try OutgoingVideo(movie: oversized, poster: original.poster, seconds: 1)
        precondition(ReviewedVideoBatch((1...4).map { _ in PickedVideo(payload: maxCopy) }) == nil)

        let originals = ReviewedVideoBatch([PickedVideo(payload: original), PickedVideo(payload: original)])!
        precondition(originals.original && originals.originalBytes == original.original!.staging.expectedBytes * 2)
        let offline = await demo.sendVideoBatch(originals, to: "demo_lin", confirmedRecipient: "demo_lin",
                                                using: FixtureTextDriver(), permits: { true })
        precondition(offline == .notStarted)

        let account = "video_batch_fixture", thread = "video_batch_peer"
        let disk = MovieDisk()
        let inbox = DemoStore(liveAccount: account, disk: disk)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "24", threadID: thread, body: "fixture", outgoing: false, timestamp: 100)
            ], deferred: [])
        }
        let driver = MovieDriver(account: account, disk: disk)
        let foreign = MovieDriver(account: "another", disk: disk)
        let misdirected = await inbox.sendVideoBatch(reviewed, to: thread, confirmedRecipient: "other",
                                                    using: driver, permits: { true })
        let wrong = await inbox.sendVideoBatch(reviewed, to: thread, confirmedRecipient: thread,
                                              using: foreign, permits: { true })
        precondition(misdirected == .notStarted && wrong == .notStarted && driver.calls == 0 && foreign.calls == 0)

        var sequence: [UInt32] = []
        driver.respond = { video, step in
            precondition(inbox.attachmentBatchProgress?.kind == .video)
            precondition(inbox.attachmentBatchProgress?.confirmed == step - 1)
            sequence.append(video.video.seconds)
            let overlap = await inbox.sendVideoBatch(reviewed, to: thread, confirmedRecipient: thread,
                                                     using: driver, permits: { true })
            precondition(overlap == .notStarted)
            return step == 1 ? .accepted("804") : .needsReview
        }
        let uncertain = await inbox.sendVideoBatch(reviewed, to: thread, confirmedRecipient: thread,
                                                   using: driver, permits: { true })
        driver.respond = nil
        precondition(uncertain == .stopped(confirmed: 1, total: 3, reason: .needsReview))
        precondition(sequence == [3, 1] && inbox.attachmentBatchProgress == nil)

        var open = true
        driver.respond = { _, _ in open = false; return .accepted("805") }
        let interrupted = await inbox.sendVideoBatch(reviewed, to: thread, confirmedRecipient: thread,
                                                      using: driver, permits: { open })
        precondition(interrupted == .stopped(confirmed: 1, total: 3, reason: .interrupted) && driver.calls == 3)
        driver.respond = { video, step in
            precondition(video.video.summary.originalSource == original.summary.originalSource)
            return .accepted(String(810 + step))
        }
        let complete = await inbox.sendVideoBatch(originals, to: thread, confirmedRecipient: thread,
                                                  using: driver, permits: { true })
        driver.respond = nil
        precondition(complete == .complete(2) && driver.calls == 5)
        let reloaded = DemoStore(liveAccount: account, disk: disk)
        precondition(reloaded.snapshot.messages.filter { $0.attachedVideo?.originalSource != nil }.count == 2)
    }
}
