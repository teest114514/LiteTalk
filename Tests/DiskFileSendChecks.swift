import CryptoKit
import Foundation

private final class DiskFileTestPersistence: InboxPersistence {
    var data: Data?
    var offline = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if offline { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@MainActor
private final class DiskFileTestDriver: DiskFileSubmissionDriver, FileSubmissionDriver {
    let account = "fixture"
    let disk: DiskFileTestPersistence
    let store: DemoStore
    var calls = 0
    var outcome: TextSubmissionOutcome = .needsReview
    var review: FailedFileRetry?

    init(disk: DiskFileTestPersistence, store: DemoStore) {
        self.disk = disk; self.store = store
    }

    func submitDiskFile(_ input: DiskFileSubmission) async -> TextSubmissionOutcome {
        calls += 1
        precondition(store.ownsPendingDiskFile(input))
        let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        let row = persisted.messages.last!
        precondition(row.delivery?.phase == .submitting && row.threadID == input.confirmedRecipient)
        precondition(row.attachedFile?.sourceSHA256 == input.file.sha256 && row.attachedFile?.protectedPacket == nil)
        precondition(persisted.messages.count < 10)
        if let review { expectRetry(input.delivery, file: .disk(input.file), review: review, snapshot: persisted) }
        return outcome
    }

    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(persisted.messages.last?.delivery?.manualFileSHA256 == input.file.sha256)
        if let review { expectRetry(input.delivery, file: .ordinary(input.file), review: review, snapshot: persisted) }
        return outcome
    }

    private func expectRetry(_ delivery: TextDelivery, file: PickedOutgoingFile, review: FailedFileRetry, snapshot: InboxSnapshot) {
        precondition(store.ownsFileRetry(delivery, file: file, reviewed: review))
        precondition(snapshot.messages.first(where: { $0.key == review.key })?.delivery?.retryOperation == delivery.operation)
        precondition(delivery.operation != review.original.operation && delivery.clientID != review.original.clientID)
    }
}

@MainActor @main
private enum DiskFileSendChecks {
    static func main() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let provider = parent.appendingPathComponent("已确认的附件.txt")
        try Data([0x5a]).write(to: provider)
        let fd = try FileHandle(forWritingTo: provider)
        let length = UInt64(OutgoingFile.maxBytes) + 3
        try fd.truncate(atOffset: length)
        try fd.close()
        precondition((try? PickedOutgoingFile.read(provider, allowDisk: false)) == nil)
        let selected = try PickedOutgoingFile.read(provider, allowDisk: true)
        guard case .disk(let file) = selected else { preconditionFailure("large file not staged") }
        let stagedURL = file.staging.url
        precondition(file.summary.byteCount == length && file.summary.isValid)
        var expected = SHA256()
        expected.update(data: Data([0x5a]))
        let zeros = Data(repeating: 0, count: 1024 * 1024)
        for _ in 0..<16 { expected.update(data: zeros) }
        expected.update(data: Data([0, 0]))
        precondition(file.sha256 == expected.finalize().map { String(format: "%02x", $0) }.joined())
        try Data("provider changed".utf8).write(to: provider)
        precondition(file.staging.ready && stagedURL != provider)
        do {
            let handles = try file.staging.openSendHandles()
            let read = FileHandle(fileDescriptor: handles.source, closeOnDealloc: false)
            let actual = try read.read(upToCount: 1)
            precondition(actual == Data([0x5a]))
            withExtendedLifetime(handles) {}
        }

        let disk = DiskFileTestPersistence()
        let store = DemoStore(liveAccount: "fixture", disk: disk)
        let driver = DiskFileTestDriver(disk: disk, store: store)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id:"1", threadID:"peer", body:"hello", outgoing:false, timestamp:1)
            ], deferred: [])
        }
        let wrong = await store.sendDiskFile(file, to: "peer", confirmedRecipient: "other", using: driver)
        disk.offline = true
        let unwritten = await store.sendDiskFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        disk.offline = false
        precondition(!wrong && !unwritten && driver.calls == 0)
        let saved = await store.sendDiskFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(saved && driver.calls == 1)
        let reopened = DemoStore(liveAccount: "fixture", disk: disk)
        let rows = reopened.history("peer").filter(\.isLocal)
        precondition(rows.count == 1 && rows[0].delivery?.phase == .needsReview)
        precondition(rows[0].attachedFile?.sourceSHA256 == file.sha256 && rows[0].attachedFile?.protectedPacket == nil)
        let checkpoint = try JSONEncoder().encode(reopened.snapshot)
        precondition(checkpoint.count < 4096)
        precondition(reopened.failedFileRetry(rows[0].key) == nil)
        driver.outcome = .notSubmitted
        let second = await store.sendDiskFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(second)
        let diskKey = store.snapshot.messages.last!.key
        let diskReview = store.failedFileRetry(diskKey)!
        precondition(diskReview.sha256 == file.sha256)
        let changed = try? await diskReview.prepare(provider)
        precondition(changed == nil)
        try Data([0x5a]).write(to: provider)
        let again = try FileHandle(forWritingTo: provider)
        try again.truncate(atOffset: length)
        try again.close()
        let exactLarge = try await diskReview.prepare(provider)
        guard case .disk = exactLarge else { preconditionFailure("Retry must preserve the disk route") }
        driver.review = diskReview
        driver.outcome = .accepted("27")
        let largeResult = await store.submitReviewedFileRetry(diskReview, selected: exactLarge, confirmedRecipient: "peer",
                                                              permitted: { true }, using: driver)
        guard case .attempt(_, .accepted) = largeResult else { preconditionFailure("Expected large retry receipt") }
        precondition(store.failedFileRetry(diskKey) == nil)

        let tinyURL = parent.appendingPathComponent("tiny.bin")
        let tiny = try OutgoingFile(name: tinyURL.lastPathComponent, bytes: Data([1, 2, 3]))
        driver.review = nil
        driver.outcome = .rejected
        let third = await store.sendFile(tiny, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(third)
        let tinyKey = store.snapshot.messages.last!.key
        let restored = DemoStore(liveAccount: "fixture", disk: disk)
        let smallReview = restored.failedFileRetry(tinyKey)!
        try Data([3, 2, 1]).write(to: tinyURL)
        let mismatch = try? await smallReview.prepare(tinyURL)
        precondition(mismatch == nil)
        try tiny.bytes.write(to: tinyURL)
        let exactSmall = try await smallReview.prepare(tinyURL)
        guard case .ordinary = exactSmall else { preconditionFailure("Retry must preserve the ordinary route") }
        let smallDriver = DiskFileTestDriver(disk: disk, store: restored)
        smallDriver.review = smallReview
        let another = await restored.submitReviewedFileRetry(smallReview, selected: exactSmall, confirmedRecipient: "other",
                                                            permitted: { true }, using: smallDriver)
        precondition(another == .noLongerEligible && smallDriver.calls == 0)
        disk.offline = true
        let notSaved = await restored.submitReviewedFileRetry(smallReview, selected: exactSmall, confirmedRecipient: "peer",
                                                             permitted: { true }, using: smallDriver)
        disk.offline = false
        precondition(notSaved == .storageUnavailable && smallDriver.calls == 0 && restored.failedFileRetry(tinyKey) == smallReview)
        let sent = await restored.submitReviewedFileRetry(smallReview, selected: exactSmall, confirmedRecipient: "peer",
                                                         permitted: { true }, using: smallDriver)
        guard case .attempt(let ambiguous, .needsReview) = sent else { preconditionFailure("Expected ambiguous send") }
        let final = DemoStore(liveAccount: "fixture", disk: disk)
        precondition(final.failedFileRetry(tinyKey) == nil && final.failedFileRetry(ambiguous) == nil && smallDriver.calls == 1)
        let reuseDriver = DiskFileTestDriver(disk: disk, store: final)
        reuseDriver.outcome = .completedFileUpload
        let storedUpload = await final.sendDiskFile(file, to: "peer", confirmedRecipient: "peer", using: reuseDriver)
        precondition(storedUpload)
        let pending = final.snapshot.messages.last!.key
        let upload = final.failedFileRetry(pending)!
        precondition(upload.original.completedUploadPending == true && upload.original.phase == .notSubmitted)
        let beforeResume = final.snapshot.messages.count
        let declined = await final.resumeCompletedUpload(upload, confirmedRecipient: "other", permitted: { true }) { _ in
            preconditionFailure("wrong recipient reached final submit")
        }
        precondition(declined == .noLongerEligible)
        let revived = await final.resumeCompletedUpload(upload, confirmedRecipient: "peer", permitted: { true }) { intent in
            precondition(intent.operation == upload.original.operation && intent.clientID == upload.original.clientID)
            precondition(final.ownsCompletedUploadSubmission(intent, reviewed: upload))
            let saved = DemoStore(liveAccount: "fixture", disk: disk)
            precondition(saved.failedFileRetry(pending) == nil) // Already claimed; no reopen replay.
            precondition(saved.snapshot.messages.count == beforeResume)
            return .accepted("28")
        }
        precondition(revived == .attempt(pending, .accepted) && final.failedFileRetry(pending) == nil)
        print("Disk file send checks passed: exact source retries, same-operation upload reuse, and durable no-replay admission.")
    }
}
