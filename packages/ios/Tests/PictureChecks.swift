import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

private final class PictureDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class PictureDriver: PictureSubmissionDriver {
    let account: String
    let disk: PictureDisk
    var taps = 0
    var failReceipt = false
    var outcome: TextSubmissionOutcome = .accepted("931")
    var output: ((PictureSubmission, Int) -> TextSubmissionOutcome)?

    init(account: String, disk: PictureDisk) {
        self.account = account
        self.disk = disk
    }

    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome {
        taps += 1
        let stored = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let row = stored.messages.first { $0.delivery?.operation == intent.delivery.operation }
        precondition(row?.delivery == intent.delivery && row?.localPicture == true)
        precondition(row?.originalPhotoSource == intent.picture.originalSource)
        precondition(intent.delivery.phase == .submitting && intent.delivery.recipient == intent.confirmedRecipient)
        precondition(disk.bytes!.range(of: Data(intent.picture.jpeg.base64EncodedString().prefix(64).utf8)) == nil)
        if failReceipt { disk.rejectWrites = true }
        return output?(intent, taps) ?? outcome
    }
}

@MainActor
@main
private enum PictureChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--retry-only") {
            try await checksRetry()
            return
        }
        if CommandLine.arguments.contains("--download-staging-only") {
            let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
            try checksVerifiedOriginalExport(jpeg)
            print("Original picture staging passed: announced and unannounced bounds, validated byte count, and unchanged export.")
            return
        }
        let disk = PictureDisk()
        let inbox = DemoStore(liveAccount: "picture_fixture", disk: disk)
        let image = AttachedPicture(variants: [.standard, .thumbnail], protectedPacket: Data([1, 2, 3, 4]))
        let row = ChatMessage(id: "31", threadID: "peer", body: "图片", outgoing: false,
                              timestamp: 1_700_000_000, attachedImage: image)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [row], deferred: [])
        }
        precondition(inbox.picture(for: row.key) == image)
        precondition(inbox.picture(for: .init(threadID: "elsewhere", serverOrLocalID: row.id)) == nil)
        precondition(inbox.quoteOriginal(row.key) == nil, "image notice cannot become a plain-text quote")
        let recovered = DemoStore(liveAccount: "picture_fixture", disk: disk)
        precondition(recovered.picture(for: row.key) == image)
        let expanded = AttachedPicture(variants: [.standard, .thumbnail, .original], protectedPacket: image.protectedPacket)
        precondition(expanded.enriches(image))
        precondition(!AttachedPicture(variants: expanded.variants, protectedPacket: Data([4])).enriches(image))
        let foreign = DemoStore(liveAccount: "other", disk: disk)
        precondition(foreign.picture(for: row.key) == nil)
        await recovered.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [row.key])
        }
        precondition(recovered.picture(for: row.key) == nil)
        let after = try JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(after.messages.first?.attachedImage == nil, "remove the stored preview descriptor after recall")
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        try checksVerifiedOriginalExport(jpeg)
        let picture = OutgoingPicture(jpeg: jpeg)!
        precondition(OutgoingPicture(jpeg: jpeg.dropLast()) == nil)
        let original = try checksPickerConversion(jpeg)

        let driver = PictureDriver(account: "picture_fixture", disk: disk)
        let wrongAccount = PictureDriver(account: "another", disk: disk)
        let wrongThread = await recovered.sendPicture(picture, to: "peer", confirmedRecipient: "elsewhere", using: driver)
        let foreignSend = await recovered.sendPicture(picture, to: "peer", confirmedRecipient: "peer", using: wrongAccount)
        precondition(!wrongThread && !foreignSend && driver.taps == 0 && wrongAccount.taps == 0)
        disk.rejectWrites = true
        let blocked = await recovered.sendPicture(picture, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!blocked && driver.taps == 0)
        disk.rejectWrites = false

        let sent = await recovered.sendPicture(picture, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.taps == 1)
        let local = recovered.history("peer").first { $0.localPicture == true }!
        precondition(recovered.displayPhase(local) == .accepted && local.delivery?.serverID == "931")
        let falseMerge = ChatMessage(id: "932", threadID: "peer", body: "图片", outgoing: true, timestamp: 1_700_000_600)
        let canonical = ChatMessage(id: "931", threadID: "peer", body: "图片", outgoing: true,
                                    timestamp: 1_700_000_600, attachedImage: image)
        await recovered.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [falseMerge], deferred: [])
        }
        precondition(recovered.history("peer").contains(local))
        await recovered.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [canonical], deferred: [])
        }
        precondition(!recovered.history("peer").contains(local) && recovered.picture(for: canonical.key) == image)

        driver.failReceipt = true
        let interrupted = await recovered.sendPicture(picture, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!interrupted && driver.taps == 2)
        disk.rejectWrites = false
        let restored = DemoStore(liveAccount: "picture_fixture", disk: disk)
        let review = restored.history("peer").first { $0.localPicture == true }!
        precondition(restored.displayPhase(review) == .needsReview)
        let replay = await restored.submitText(review.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)

        driver.failReceipt = false
        driver.outcome = .accepted("934")
        let originalSent = await restored.sendPicture(original, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(originalSent && driver.taps == 3)
        let localOriginal = restored.history("peer").first { $0.delivery?.serverID == "934" }
        precondition(localOriginal?.originalPhotoSource == original.originalSource)
        let originalBytes = try Data(contentsOf: original.original!.staging.url)
        precondition(disk.bytes!.range(of: Data(originalBytes.base64EncodedString().prefix(64).utf8)) == nil)

        let fixture = DemoStore(source: FixturePacketSource(), disk: PictureDisk())
        let originalInDemo = await fixture.sendPicture(original, to: "demo_yu", confirmedRecipient: "demo_yu", using: FixtureTextDriver())
        precondition(!originalInDemo)
        let simulated = await fixture.sendPicture(picture, to: "demo_yu", confirmedRecipient: "demo_yu", using: FixtureTextDriver())
        precondition(simulated && fixture.history("demo_yu").contains { fixture.displayPhase($0) == .simulated })
        await checksBatch(jpeg: jpeg, original: original)
        print("Picture checks passed: single and batch scope, ordered sends, stop-on-review, and durable media receipts.")
    }

    private static func checksRetry() async throws {
        let disk = PictureDisk()
        let account = "picture_fixture", peer = "image_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "11", threadID: peer, body: "fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let url = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try jpeg.write(to: url)
        let normal = try PickedPhoto.importImage(url).picture
        let original = try PickedOriginalPhoto.importImage(url).picture
        var differentJPEG = normal.jpeg
        differentJPEG.insert(0, at: differentJPEG.count - 2)
        let different = OutgoingPicture(jpeg: differentJPEG)!

        let initial = PictureDriver(account: account, disk: disk)
        initial.outcome = .rejected
        let normalRecorded = await store.sendPicture(normal, to: peer, confirmedRecipient: peer, using: initial)
        precondition(normalRecorded && initial.taps == 1)
        let normalRow = store.snapshot.messages.last!
        precondition(store.localSendTasks().contains { $0.key == normalRow.key && $0.mediaKind == "image" })
        let normalReview = store.failedPictureRetry(normalRow.key)!
        var legacy = normalReview.original
        legacy.manualPictureFingerprint = nil
        precondition(legacy.validates(message: normalRow, in: account) && legacy.failedManualPictureFingerprint(normalRow) == nil)
        var automated = legacy
        automated.mcpPictureFingerprint = String(repeating: "a", count: 64)
        precondition(automated.failedManualPictureFingerprint(normalRow) == nil)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.failedPictureRetry(normalReview.key) == normalReview &&
                     normalReview.matches(normal) && !normalReview.matches(different) && !normalReview.matches(original))

        let retry = PictureDriver(account: account, disk: disk)
        retry.output = { intent, _ in
            precondition(reopened.ownsPictureRetry(intent, reviewed: normalReview))
            let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let parent = persisted.messages.first { $0.key == normalReview.key }!
            precondition(parent.delivery?.phase == .rejected && parent.delivery?.retryOperation == intent.delivery.operation)
            precondition(intent.delivery.operation != normalReview.original.operation)
            return .needsReview
        }
        let denied = await reopened.submitReviewedPictureRetry(normalReview, selected: normal, confirmedRecipient: peer,
                                                                permitted: { false }, using: retry)
        let changed = await reopened.submitReviewedPictureRetry(normalReview, selected: different, confirmedRecipient: peer,
                                                                 permitted: { true }, using: retry)
        let otherPeer = await reopened.submitReviewedPictureRetry(normalReview, selected: normal, confirmedRecipient: "other",
                                                                   permitted: { true }, using: retry)
        precondition(denied == .noLongerEligible && changed == .noLongerEligible && otherPeer == .noLongerEligible && retry.taps == 0)
        let previous = disk.bytes
        disk.rejectWrites = true
        let notSaved = await reopened.submitReviewedPictureRetry(normalReview, selected: normal, confirmedRecipient: peer,
                                                                  permitted: { true }, using: retry)
        disk.rejectWrites = false
        precondition(notSaved == .storageUnavailable && disk.bytes == previous && retry.taps == 0)
        let outcome = await reopened.submitReviewedPictureRetry(normalReview, selected: normal, confirmedRecipient: peer,
                                                                  permitted: { true }, using: retry)
        guard case .attempt(let newKey, .needsReview) = outcome else { preconditionFailure("uncertain handoff") }
        let after = DemoStore(liveAccount: account, disk: disk)
        precondition(retry.taps == 1 && after.failedPictureRetry(normalReview.key) == nil && after.failedPictureRetry(newKey) == nil)
        let replay = await after.submitReviewedPictureRetry(normalReview, selected: normal, confirmedRecipient: peer,
                                                             permitted: { true }, using: retry)
        precondition(replay == .noLongerEligible && retry.taps == 1)

        initial.outcome = .notSubmitted
        let batch = await after.sendPictureBatch(ReviewedPictureBatch([.init(picture: original)])!,
            to: peer, confirmedRecipient: peer, using: initial, permits: { true })
        precondition(batch == .stopped(confirmed: 0, total: 1, reason: .notSubmitted))
        let originalReview = after.failedPictureRetry(after.snapshot.messages.last!.key)!
        let reselected = try PickedOriginalPhoto.importImage(url).picture
        precondition(originalReview.matches(reselected) && !originalReview.matches(normal))
        let samePreview = OutgoingPicture(jpeg: reselected.jpeg, original: reselected.original)!
        precondition(originalReview.matches(samePreview))
        var alteredJPEG = jpeg
        alteredJPEG.insert(0, at: alteredJPEG.count - 2)
        try alteredJPEG.write(to: url)
        let changedSource = try DiskOutgoingFile.stage(url, name: "photo.jpg", minimum: 1,
                                                       maximum: OutgoingPicture.maxOriginalBytes)
        let wrongSource = OutgoingPicture(jpeg: reselected.jpeg, original: changedSource)!
        precondition(!originalReview.matches(wrongSource))
        retry.output = { intent, _ in
            precondition(after.ownsPictureRetry(intent, reviewed: originalReview))
            return .accepted("931")
        }
        let resent = await after.submitReviewedPictureRetry(originalReview, selected: reselected, confirmedRecipient: peer,
                                                              permitted: { true }, using: retry)
        guard case .attempt(let acceptedKey, .accepted) = resent else { preconditionFailure("original retry") }
        let final = DemoStore(liveAccount: account, disk: disk)
        precondition(retry.taps == 2 && final.failedPictureRetry(originalReview.key) == nil &&
                     final.failedPictureRetry(acceptedKey) == nil)
        print("Picture retry checks passed: exact JPEG and quality, durable scope, atomic retry, and no ambiguous replay.")
    }

    private static func checksBatch(jpeg: Data, original: OutgoingPicture) async {
        let account = "batch_fixture", peer = "batch_peer"
        let disk = PictureDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            let seed = ChatMessage(id: "201", threadID: peer, body: "照片会话", outgoing: false, timestamp: 101)
            return .init(cursor: [1], hasMore: false, messages: [seed], deferred: [])
        }
        // The picker supplied an ordered list. A review keeps exact
        // identities even if two photos would have identical visible content.
        let frames = (0..<3).map { i -> PickedPhoto in
            var jpeg = jpeg
            jpeg.insert(UInt8(i), at: jpeg.count - 2)
            return .init(picture: OutgoingPicture(jpeg: jpeg)!)
        }
        let batch = ReviewedPictureBatch(frames)!
        let kept = batch.keeping([frames[2].id, frames[0].id])!
        precondition(kept.photos.map(\.id) == [frames[0].id, frames[2].id])
        precondition(batch.keeping([UUID()]) == nil && batch.keeping([]) == nil)
        precondition(ReviewedPictureBatch([frames[0], frames[0]]) == nil)
        precondition(ReviewedPictureBatch([frames[0], PickedPhoto(picture: original)]) == nil)
        precondition(ReviewedPictureBatch((0...ReviewedPictureBatch.limit).map { _ in PickedPhoto(picture: frames[0].picture) }) == nil)

        let driver = PictureDriver(account: account, disk: disk)
        let other = PictureDriver(account: "different", disk: disk)
        let wrongPeer = await store.sendPictureBatch(batch, to: peer, confirmedRecipient: "other",
                                                     using: driver, permits: { true })
        let wrongAccount = await store.sendPictureBatch(batch, to: peer, confirmedRecipient: peer,
                                                        using: other, permits: { true })
        precondition(wrongPeer == .notStarted && wrongAccount == .notStarted && driver.taps == 0 && other.taps == 0)
        var received: [Data] = []
        driver.output = { intent, step in
            precondition(intent.confirmedRecipient == peer && store.pictureBatchProgress?.confirmed == step - 1)
            received.append(intent.picture.jpeg)
            return step == 1 ? .accepted("401") : .needsReview
        }
        let uncertain = await store.sendPictureBatch(batch, to: peer, confirmedRecipient: peer,
                                                     using: driver, permits: { true })
        precondition(uncertain == .stopped(confirmed: 1, total: 3, reason: .needsReview))
        precondition(received == frames.prefix(2).map { $0.picture.jpeg } && store.pictureBatchProgress == nil)
        let reloaded = DemoStore(liveAccount: account, disk: disk)
        precondition(reloaded.snapshot.messages.compactMap { $0.delivery?.phase } == [.accepted, .needsReview])

        var permitted = true
        driver.output = { _, _ in permitted = false; return .accepted("402") }
        let interrupted = await store.sendPictureBatch(kept, to: peer, confirmedRecipient: peer,
                                                        using: driver, permits: { permitted })
        precondition(interrupted == .stopped(confirmed: 1, total: 2, reason: .interrupted) && driver.taps == 3)

        driver.output = { _, _ in .accepted("402") } // Never count another row's receipt.
        let repeatedReceipt = await store.sendPictureBatch(batch, to: peer, confirmedRecipient: peer,
                                                          using: driver, permits: { true })
        precondition(repeatedReceipt == .stopped(confirmed: 0, total: 3, reason: .needsReview) && driver.taps == 4)

        driver.output = { _, _ in .accepted("403") }
        driver.failReceipt = true
        let receiptNotSaved = await store.sendPictureBatch(batch, to: peer, confirmedRecipient: peer,
                                                          using: driver, permits: { true })
        precondition(receiptNotSaved == .stopped(confirmed: 0, total: 3, reason: .needsReview) && driver.taps == 5)
        driver.failReceipt = false
        disk.rejectWrites = false

        let originals = ReviewedPictureBatch([PickedPhoto(picture: original), PickedPhoto(picture: original)])!
        driver.output = { intent, step in
            precondition(intent.picture.originalSource == original.originalSource)
            return .accepted(String(500 + step))
        }
        let success = await store.sendPictureBatch(originals, to: peer, confirmedRecipient: peer,
                                                   using: driver, permits: { true })
        precondition(success == .complete(2) && driver.taps == 7)
        let savedOriginals = store.snapshot.messages.filter { $0.originalPhotoSource == original.originalSource }
        precondition(savedOriginals.count == 2)
    }

    private static func checksVerifiedOriginalExport(_ original: Data) throws {
        let count = UInt64(original.count)
        precondition(OriginalPictureOffer(bridgeCode: 0) == nil)
        precondition(OriginalPictureOffer(bridgeCode: count) == .known(count))
        precondition(OriginalPictureOffer(bridgeCode: .max) == .unannounced)
        let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        func receipt(format: String, count: Int) throws -> OriginalPictureReceipt {
            let result = try JSONSerialization.data(withJSONObject: [
                "file": ["byteCount": count, "sha256": digest], "format": format
            ])
            return try JSONDecoder().decode(OriginalPictureReceipt.self, from: result)
        }
        let exact = try receipt(format: "jpg", count: original.count)
        let incorrect = try receipt(format: "jpg", count: original.count + 1)
        precondition((try? receipt(format: "html", count: original.count)) == nil)
        let offers: [OriginalPictureOffer] = [.known(count), .unannounced]
        for offer in offers {
            let staging = try StagedOriginalPicture.prepare(offer)
            precondition((try? StagedOriginalPicture(staging: staging, receipt: exact)) == nil,
                         "an unwritten original cannot be exported")
            if offer == .unannounced {
                let descriptor = FileHandle(fileDescriptor: staging.descriptor, closeOnDealloc: false)
                try descriptor.write(contentsOf: original)
                try descriptor.synchronize()
                precondition(!staging.ready && !staging.matches(exact.file))
                precondition((try? staging.openSendHandles()) == nil)
            } else {
                try staging.writeDemo(original)
            }
            precondition((try? StagedOriginalPicture(staging: staging, receipt: incorrect)) == nil)
            let exported = try StagedOriginalPicture(staging: staging, receipt: exact)
            let data = try Data(contentsOf: exported.url)
            precondition(exported.ready && !staging.ready && exported.byteCount == count &&
                         exported.url.pathExtension == "jpg" && data == original)
        }
        precondition((try? StagedOriginalPicture.prepare(.known(StagedOriginalPicture.maxBytes + 1))) == nil)
    }

    private static func checksPickerConversion(_ jpeg: Data) throws -> OutgoingPicture {
        let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        let raster = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        let stage = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("temporary-photo-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        let marked = CGImageDestinationCreateWithURL(stage as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(marked, raster, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 34.5, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 67.8, kCGImagePropertyGPSLongitudeRef: "E"
            ]
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(marked))
        let prepared = try PickedPhoto.importImage(stage)
        let preview = CGImageSourceCreateWithData(prepared.picture.jpeg as CFData, nil)!
        let read = CGImageSourceCopyPropertiesAtIndex(preview, 0, nil)! as NSDictionary
        precondition(read[kCGImagePropertyGPSDictionary] == nil)
        precondition((read[kCGImagePropertyPixelWidth] as? Int) == 300 &&
                     (read[kCGImagePropertyPixelHeight] as? Int) == 480)
        let unchanged = try PickedOriginalPhoto.importImage(stage).picture
        let bytes = try Data(contentsOf: stage)
        let staged = try Data(contentsOf: unchanged.original!.staging.url)
        precondition(!unchanged.convertedToJPEG && staged == bytes && unchanged.jpeg != bytes)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        precondition(unchanged.originalSource?.sha256 == digest)
        let display = CGImageSourceCreateWithData(unchanged.jpeg as CFData, nil)!
        let displayProperties = CGImageSourceCopyPropertiesAtIndex(display, 0, nil)! as NSDictionary
        precondition(displayProperties[kCGImagePropertyGPSDictionary] == nil)
        precondition(displayProperties[kCGImagePropertyPixelWidth] as? Int == 300 &&
                     displayProperties[kCGImagePropertyPixelHeight] as? Int == 480)

        let png = stage.appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: png) }
        let pngWriter = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(pngWriter, raster, nil)
        precondition(CGImageDestinationFinalize(pngWriter))
        let converted = try PickedOriginalPhoto.importImage(png).picture
        let convertedImage = CGImageSourceCreateWithURL(converted.original!.staging.url as CFURL, nil)!
        let convertedProperties = CGImageSourceCopyPropertiesAtIndex(convertedImage, 0, nil)! as NSDictionary
        precondition(converted.convertedToJPEG && (CGImageSourceGetType(convertedImage)! as String) == UTType.jpeg.identifier)
        precondition(convertedProperties[kCGImagePropertyPixelWidth] as? Int == raster.width &&
                     convertedProperties[kCGImagePropertyPixelHeight] as? Int == raster.height)
        return unchanged
    }
}
