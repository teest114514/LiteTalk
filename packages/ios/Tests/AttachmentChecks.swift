import Foundation

private final class AttachmentDisk: InboxPersistence {
    var bytes: Data?
    var readOnly = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class FileDriver: FileSubmissionDriver {
    let account: String
    let disk: AttachmentDisk
    var calls = 0
    var failReceipt = false

    init(_ account: String, _ disk: AttachmentDisk) {
        self.account = account
        self.disk = disk
    }

    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let stored = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let pending = stored.messages.first { $0.delivery == input.delivery }
        precondition(input.delivery.phase == .submitting)
        precondition(input.delivery.recipient == input.confirmedRecipient)
        precondition(pending?.attachedFile == input.file.summary)
        precondition(disk.bytes!.range(of: input.file.bytes) == nil)
        precondition(disk.bytes!.range(of: Data(input.file.bytes.base64EncodedString().utf8)) == nil)
        if failReceipt { disk.readOnly = true }
        return .accepted("61")
    }
}

@MainActor
private final class MixedFileDriver: FileSubmissionDriver, DiskFileSubmissionDriver, PictureSubmissionDriver, VideoSubmissionDriver, TextSubmissionDriver {
    let account: String
    let disk: AttachmentDisk
    var calls: [(name: String, disk: Bool)] = []
    var outcome: (String) -> TextSubmissionOutcome = { _ in .needsReview }
    var probe: (() async -> Void)?
    var reviewedText: TextSubmission?

    init(_ account: String, _ disk: AttachmentDisk) {
        self.account = account
        self.disk = disk
    }

    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome {
        precondition(input.confirmedRecipient == input.delivery.recipient && input.delivery.account == account)
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(saved.messages.contains { $0.delivery == input.delivery && $0.attachedFile == input.file.summary })
        calls.append((input.file.name, false))
        await probe?()
        return outcome(input.file.name)
    }

    func submit(_ input: TextSubmission) async -> TextSubmissionOutcome {
        precondition(input.confirmedRecipient == input.delivery.recipient && input.delivery.account == account)
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(snapshot.messages.contains { $0.delivery == input.delivery && $0.body == input.body })
        reviewedText = input
        calls.append(("text", false))
        return outcome("text")
    }

    func submitPicture(_ input: PictureSubmission) async -> TextSubmissionOutcome {
        precondition(input.confirmedRecipient == input.delivery.recipient && input.delivery.account == account)
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(snapshot.messages.contains { $0.delivery == input.delivery && $0.localPicture == true })
        calls.append(("image", false))
        return outcome("image")
    }

    func submitVideo(_ input: VideoSubmission) async -> TextSubmissionOutcome {
        precondition(input.confirmedRecipient == input.delivery.recipient && input.delivery.account == account)
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(snapshot.messages.contains { $0.delivery == input.delivery && $0.attachedVideo == input.video.summary })
        calls.append(("video", false))
        return outcome("video")
    }

    func submitDiskFile(_ input: DiskFileSubmission) async -> TextSubmissionOutcome {
        precondition(input.confirmedRecipient == input.delivery.recipient && input.delivery.account == account)
        let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(saved.messages.contains { $0.delivery == input.delivery && $0.attachedFile == input.file.summary })
        precondition(input.file.staging.ready)
        calls.append((input.file.staging.name, true))
        await probe?()
        return outcome(input.file.staging.name)
    }
}

@MainActor
@main
private enum AttachmentChecks {
    static func main() async throws {
        let fixture = DemoStore(source: FixturePacketSource(), disk: AttachmentDisk())
        fixture.refresh()
        let example = MessageKey(threadID: "demo_notes", serverOrLocalID: "1013")
        let exampleBytes = try fixture.demoFile(for: example)
        precondition(exampleBytes == Data("小而美 · 示例附件\n这是本机演示文件，没有连接微信。\n".utf8))
        precondition(fixture.file(for: example)?.name == "小而美示例.txt")
        let unrelated = MessageKey(threadID: "demo_lin", serverOrLocalID: "1013")
        precondition((try? fixture.demoFile(for: unrelated)) == nil)

        let disk = AttachmentDisk()
        let store = DemoStore(liveAccount: "file_fixture", disk: disk)
        let incoming = ChatMessage(id: "60", threadID: "peer", body: "文件", outgoing: false,
                                   timestamp: 1_700_000_000,
                                   attachedFile: .init(name: "报告.pdf", byteCount: 4, protectedPacket: Data([1, 2])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        precondition(store.file(for: incoming.key) == incoming.attachedFile)
        precondition(store.quoteOriginal(incoming.key) == nil)
        precondition(DemoStore(liveAccount: "other", disk: disk).file(for: incoming.key) == nil)
        precondition(store.file(for: .init(threadID: "elsewhere", serverOrLocalID: "60")) == nil)

        let file = try checkedLocalRead()
        let driver = FileDriver("file_fixture", disk)
        let wrongDriver = FileDriver("elsewhere", disk)
        let wrongTarget = await store.sendFile(file, to: "peer", confirmedRecipient: "elsewhere", using: driver)
        let wrongAccount = await store.sendFile(file, to: "peer", confirmedRecipient: "peer", using: wrongDriver)
        precondition(!wrongTarget && !wrongAccount && driver.calls == 0 && wrongDriver.calls == 0)
        disk.readOnly = true
        let writeBlocked = await store.sendFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!writeBlocked && driver.calls == 0)
        disk.readOnly = false
        let successful = await store.sendFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(successful && driver.calls == 1)
        let local = store.history("peer").first { $0.isLocal }!
        precondition(store.displayPhase(local) == .accepted)

        let canonical = ChatMessage(id: "61", threadID: "peer", body: "文件", outgoing: true,
                                    timestamp: 1_700_000_000,
                                    attachedFile: .init(name: file.name, byteCount: UInt64(file.bytes.count),
                                                        protectedPacket: Data([7, 11])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [], recalls: [incoming.key])
        }
        precondition(!store.history("peer").contains(local) && store.file(for: canonical.key) == canonical.attachedFile)
        precondition(store.file(for: incoming.key) == nil)

        driver.failReceipt = true
        let interrupted = await store.sendFile(file, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!interrupted && driver.calls == 2)
        disk.readOnly = false
        let reopened = DemoStore(liveAccount: "file_fixture", disk: disk)
        precondition(reopened.file(for: incoming.key) == nil)
        let review = reopened.history("peer").first { $0.isLocal }!
        precondition(reopened.displayPhase(review) == .needsReview)
        let replay = await reopened.submitText(review.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)

        let simulated = await fixture.sendFile(file, to: "demo_lin", confirmedRecipient: "demo_lin", using: FixtureTextDriver())
        precondition(simulated && fixture.history("demo_lin").contains { fixture.displayPhase($0) == .simulated })
        try await checkedFileBatch()
        try await checkConversationDraft()
        try await checkTextAndAttachments()
        print("Attachment checks passed: file limits, mixed drafts, text-first ordering, and stop on uncertain delivery.")
    }

    private static func checkedFileBatch() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("test-batch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = folder.appendingPathComponent("one.txt")
        let diskURL = folder.appendingPathComponent("two.bin")
        let three = folder.appendingPathComponent("three.txt")
        let firstBytes = Data("a private batch payload".utf8)
        try firstBytes.write(to: one)
        try Data([0]).write(to: diskURL)
        let diskHandle = try FileHandle(forWritingTo: diskURL)
        try diskHandle.truncate(atOffset: UInt64(OutgoingFile.maxBytes) + 1)
        try diskHandle.close()
        try Data("third".utf8).write(to: three)
        let choices = try ReviewedFileBatch.read([one, diskURL, three], allowDisk: true)
        precondition(choices.files.map { $0.summary.name } == ["one.txt", "two.bin", "three.txt"])
        precondition(choices.byteCount == UInt64(OutgoingFile.maxBytes + 1 + firstBytes.count + 5))
        guard case .disk(let stage) = choices.files[1] else { preconditionFailure("large input was not staged") }
        let scopedPath = stage.staging.url
        precondition(scopedPath != diskURL && stage.staging.ready)
        precondition((try? ReviewedFileBatch.read([one, one], allowDisk: true)) == nil)
        precondition((try? ReviewedFileBatch.read([one, diskURL], allowDisk: false)) == nil)
        precondition((try? PickedOutgoingFile.read(one, allowDisk: true, remainingTotal: 0)) == nil)
        precondition((try? PickedOutgoingFile.read(one, allowDisk: true, remainingMemory: 0)) == nil)
        precondition((try? PickedOutgoingFile.read(diskURL, allowDisk: true, remainingTotal: UInt64(OutgoingFile.maxBytes))) == nil)
        let memory = Data(count: OutgoingFile.maxBytes)
        let oversized = try (1...5).map { i in PickedOutgoingFile.ordinary(try .init(name: "fixture-\(i).bin", bytes: memory)) }
        precondition(ReviewedFileBatch(oversized) == nil)

        let order = [choices.files[1].id, choices.files[0].id, choices.files[2].id]
        let batch = choices.reviewing(order)!
        precondition(batch.files.map(\.id) == order)
        precondition(choices.reviewing([UUID()]) == nil && choices.reviewing([order[0], order[0]]) == nil)
        let account = "file_batch_fixture"
        let peer = "batch_peer"
        let ledger = AttachmentDisk()
        let store = DemoStore(liveAccount: account, disk: ledger)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "703", threadID: peer, body: "fixture", outgoing: false, timestamp: 90)
            ], deferred: [])
        }
        let driver = MixedFileDriver(account, ledger)
        let foreign = MixedFileDriver("different", ledger)
        let forbidden = await store.sendFileBatch(batch, to: peer, confirmedRecipient: peer,
                                                   using: driver, diskDriver: foreign, permits: { true })
        precondition(forbidden == .notStarted && driver.calls.isEmpty)
        let misdirected = await store.sendFileBatch(batch, to: peer, confirmedRecipient: "another",
                                                    using: driver, diskDriver: driver, permits: { true })
        precondition(misdirected == .notStarted && driver.calls.isEmpty)

        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let pictures = ReviewedPictureBatch([.init(picture: OutgoingPicture(jpeg: jpeg)!)])!
        driver.probe = {
            precondition(store.attachmentBatchProgress?.kind == .file)
            let overlap = await store.sendPictureBatch(pictures, to: peer, confirmedRecipient: peer,
                                                       using: FixtureTextDriver(), permits: { true })
            precondition(overlap == .notStarted)
            let retry = await store.sendFileBatch(batch, to: peer, confirmedRecipient: peer,
                                                using: driver, diskDriver: driver, permits: { true })
            precondition(retry == .notStarted)
        }
        driver.outcome = { $0 == "two.bin" ? .accepted("704") : .needsReview }
        let sent = await store.sendFileBatch(batch, to: peer, confirmedRecipient: peer,
                                              using: driver, diskDriver: driver, permits: { true })
        driver.probe = nil
        precondition(sent == .stopped(confirmed: 1, total: 3, reason: .needsReview))
        precondition(driver.calls.map(\.name) == ["two.bin", "one.txt"] && driver.calls.map(\.disk) == [true, false])
        precondition(store.attachmentBatchProgress == nil && ledger.bytes!.range(of: firstBytes) == nil)
        try FileManager.default.removeItem(at: scopedPath)
        let changed = await store.sendFileBatch(batch, to: peer, confirmedRecipient: peer,
                                                 using: driver, diskDriver: driver, permits: { true })
        precondition(changed == .notStarted && driver.calls.count == 2)
    }

    private static func checkConversationDraft() async throws {
        let account = "mixed_fixture", thread = "mixed_peer", other = "second_peer"
        let disk = AttachmentDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "100", threadID: thread, body: "fixture", outgoing: false, timestamp: 1),
                .init(id: "101", threadID: other, body: "fixture", outgoing: false, timestamp: 2)
            ], deferred: [])
        }
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let movie = try RustSync.result(maximum: OutgoingVideo.maxBytes, copy: xm_demo_video)
        let photo = StagedConversationAttachment.picture(.init(picture: OutgoingPicture(jpeg: jpeg)!))
        let video = StagedConversationAttachment.video(.init(payload: try .init(movie: movie, poster: jpeg, seconds: 1)))
        let file = StagedConversationAttachment.file(.ordinary(try .init(name: "mixed.txt", bytes: Data([8, 7]))))
        let otherFile = StagedConversationAttachment.file(.ordinary(try .init(name: "only-other.txt", bytes: Data([2]))))
        let source = disk.bytes
        precondition(store.stageAttachments([photo], in: thread))
        let stale = store.attachmentDraft(in: thread)!
        precondition(store.stageAttachments([file, video], in: thread) && store.stageAttachments([otherFile], in: other))
        let draft = store.attachmentDraft(in: thread)!
        precondition(!draft.containsOriginalMedia)
        func stageOriginal(_ data: Data, name: String) async throws -> DiskOutgoingFile {
            let fixture = try await VerifiedStagedCopy.stage(data, name: name, maximum: data.count)
            return try DiskOutgoingFile.stage(fixture.url, name: name, minimum: 1)
        }
        let originalFile = try await stageOriginal(jpeg, name: "photo.jpg")
        let originalPhoto = StagedConversationAttachment.picture(.init(picture: OutgoingPicture(jpeg: jpeg, original: originalFile)!))
        precondition(ConversationAttachmentDraft([photo, originalPhoto])!.containsOriginalMedia)
        let originalMovie = try await stageOriginal(movie, name: "video.mp4")
        let withOriginal = try OutgoingVideo(movie: movie, poster: jpeg, seconds: 1, original: originalMovie)
        let originalVideo = StagedConversationAttachment.video(.init(payload: withOriginal))
        precondition(ConversationAttachmentDraft([video, originalVideo])!.containsOriginalMedia)
        precondition(draft.items.map(\.id) == [photo.id, file.id, video.id])
        precondition(store.attachmentDraft(in: other)?.items.map(\.id) == [otherFile.id])
        precondition(!store.stageAttachments([file], in: thread))
        precondition(!store.editAttachmentDraft(in: thread, revision: stale.id, order: []))
        precondition(!store.editAttachmentDraft(in: thread, revision: draft.id, order: [otherFile.id]))
        precondition(disk.bytes == source) // Picker materials must not reach protected inbox bytes.
        precondition(DemoStore(liveAccount: account, disk: disk).attachmentDraft(in: thread) == nil)

        let driver = MixedFileDriver(account, disk)
        let order = [video.id, photo.id, file.id]
        let denied = await store.sendAttachmentDraft(in: thread, revision: draft.id, order: order,
                                                     confirmedRecipient: other, using: driver, diskDriver: driver,
                                                     permits: { true })
        let outdated = await store.sendAttachmentDraft(in: thread, revision: stale.id, order: [photo.id],
                                                       confirmedRecipient: thread, using: driver, diskDriver: driver,
                                                       permits: { true })
        precondition(denied == .notStarted && outdated == .notStarted && driver.calls.isEmpty)
        precondition(store.attachmentDraft(in: thread)?.id == draft.id)

        driver.outcome = { $0 == "video" ? .accepted("215") : .needsReview }
        let result = await store.sendAttachmentDraft(in: thread, revision: draft.id, order: order,
                                                     confirmedRecipient: thread, using: driver, diskDriver: driver,
                                                     permits: { true })
        precondition(result == .stopped(confirmed: 1, total: 3, reason: .needsReview))
        precondition(driver.calls.map(\.name) == ["video", "image"])
        precondition(store.attachmentDraft(in: thread) == nil && store.attachmentDraft(in: other) != nil)
        let replay = await store.sendAttachmentDraft(in: thread, revision: draft.id, order: order,
                                                     confirmedRecipient: thread, using: driver, diskDriver: driver,
                                                     permits: { true })
        precondition(replay == .notStarted && driver.calls.count == 2)
        store.clearAttachmentDrafts()
        precondition(store.attachmentDraft(in: other) == nil)
    }

    private static func checkTextAndAttachments() async throws {
        let account = "combined_fixture", thread = "combined_peer", other = "combined_other"
        let disk = AttachmentDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let incoming = ChatMessage(id: "100", threadID: thread, body: "quoted", outgoing: false, timestamp: 1)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        let file = StagedConversationAttachment.file(.ordinary(try .init(name: "combined.txt", bytes: Data([8, 7]))))
        let input = ConversationComposerDraft(text: "  combined text  ", quote: incoming.key, mentions: [], mentionEveryone: false)
        guard case .saved(let text?) = store.writeComposerDraft(input, in: thread, expectedRevision: nil),
              store.stageAttachments([file], in: thread) else { preconditionFailure("fixture draft unavailable") }
        let batch = store.attachmentDraft(in: thread)!
        let reviewed = AttachmentBatchText(input: input, composerRevision: text.revision)
        let driver = MixedFileDriver(account, disk)
        let foreign = MixedFileDriver("another_account", disk)
        var queuedCallbacks = 0
        func send(_ text: AttachmentBatchText?, _ textDriver: MixedFileDriver,
                  recipient: String = thread) async -> AttachmentBatchResult {
            await store.sendAttachmentDraft(in: thread, revision: batch.id, order: [file.id],
                                            confirmedRecipient: recipient, using: driver, diskDriver: driver,
                                            text: text, textDriver: textDriver, didQueueText: { queuedCallbacks += 1 },
                                            permits: { true })
        }
        let wrongRecipient = await send(reviewed, driver, recipient: other)
        let wrongAccount = await send(reviewed, foreign)
        let stale = await send(.init(input: input, composerRevision: UUID()), driver)
        disk.readOnly = true
        let queueFailed = await send(reviewed, driver)
        disk.readOnly = false
        precondition([wrongRecipient, wrongAccount, stale, queueFailed].allSatisfy { $0 == .notStarted })
        precondition(store.attachmentDraft(in: thread)?.id == batch.id)
        precondition(store.savedComposerDraft(in: thread) == text && driver.calls.isEmpty && queuedCallbacks == 0)
        driver.outcome = { $0 == "text" ? .accepted("408") : .accepted("409") }
        let success = await send(reviewed, driver)
        precondition(success == .complete(2) && queuedCallbacks == 1)
        precondition(driver.calls.map(\.name) == ["text", "combined.txt"])
        precondition(driver.reviewedText?.body == "combined text" && driver.reviewedText?.quote?.key == incoming.key)
        precondition(store.savedComposerDraft(in: thread) == nil && store.attachmentDraft(in: thread) == nil)
        let replay = await send(reviewed, driver)
        precondition(replay == .notStarted && driver.calls.count == 2)

        guard case .saved(let retryText?) = store.writeComposerDraft(input, in: thread, expectedRevision: nil),
              store.stageAttachments([file], in: thread) else { preconditionFailure("second fixture draft unavailable") }
        let next = store.attachmentDraft(in: thread)!
        driver.outcome = { _ in .needsReview }
        let result = await store.sendAttachmentDraft(in: thread, revision: next.id, order: [file.id],
                                                     confirmedRecipient: thread, using: driver, diskDriver: driver,
                                                     text: .init(input: input, composerRevision: retryText.revision),
                                                     textDriver: driver, permits: { true })
        precondition(result == .stopped(confirmed: 0, total: 2, reason: .needsReview))
        precondition(driver.calls.map(\.name) == ["text", "combined.txt", "text"])
        let retained = store.attachmentDraft(in: thread)
        precondition(retained?.id != next.id && retained?.items.map(\.id) == [file.id])
        precondition(store.savedComposerDraft(in: thread) == nil)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.snapshot.messages.compactMap(\.delivery?.phase) == [.accepted, .accepted, .needsReview])
    }

    private static func checkedLocalRead() throws -> OutgoingFile {
        let base = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let folder = base.appendingPathComponent("test-attachment-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data("private fixture raw content".utf8)
        let url = folder.appendingPathComponent("演示报告.txt")
        try bytes.write(to: url)
        let payload = try OutgoingFile.read(url)
        precondition(payload.bytes == bytes && payload.name == "演示报告.txt")
        precondition((try? OutgoingFile.read(folder)) == nil)
        let symlink = folder.appendingPathComponent("shortcut.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        precondition((try? OutgoingFile.read(symlink)) == nil)
        precondition((try? OutgoingFile(name: "../a.txt", bytes: bytes)) == nil)
        precondition((try? OutgoingFile(name: "empty.txt", bytes: Data())) == nil)
        precondition((try? OutgoingFile(name: "big.zip", bytes: Data(count: OutgoingFile.maxBytes + 1))) == nil)
        return payload
    }
}
