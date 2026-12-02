import Foundation

private final class TaskInbox: InboxPersistence {
    private var data: Data?
    var rejectWrites = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@MainActor
private final class TaskReceiver: TextSubmissionDriver {
    let account = "demo_self"
    var requests = 0
    var outcome: TextSubmissionOutcome = .needsReview

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        requests += 1
        return outcome
    }
}

@MainActor
private final class FileReceiptFixture: FileSubmissionDriver {
    let account = "fixture_account"
    var requests = 0

    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome {
        precondition(input.delivery.account == account && input.delivery.recipient == input.confirmedRecipient)
        requests += 1
        return .accepted(String(400 + requests))
    }
}

@MainActor
@main
private enum TaskActivityChecks {
    private static func checkMomentsDownloads() {
        var momentsDownloads = LocalDownloadJournal()
        let momentsSubject = LocalDownloadTask.Subject.moments(post: "100", index: 0, preview: true)
        precondition(momentsSubject.key == nil && momentsSubject.mcpVariant == nil && !momentsSubject.quoted)
        let momentsToken = momentsDownloads.begin(momentsSubject, size: .atMost(1024))!
        precondition(momentsDownloads.begin(momentsSubject, size: nil) == nil)
        momentsDownloads.finish(momentsToken, outcome: .verified)
        precondition(momentsDownloads.recentRows.first?.id == momentsSubject && momentsSubject.title == "朋友圈预览")

    }

    static func main() async {
        checkMomentsDownloads()
        if CommandLine.arguments.contains("--moments-only") {
            print("Moments download journal checks passed: distinct subject, duplicate admission, verified completion, no chat retry binding.")
            return
        }

        if CommandLine.arguments.contains("--lookup-only") {
            await checkReceiptLookup()
            return
        }
        let now = Date.now
        let disk = TaskInbox()
        let store = DemoStore(source: FixturePacketSource(), disk: disk)
        let receiver = TaskReceiver()
        let pending = store.enqueueText("local receipt", to: "demo_yu", now: now)!
        let queued = store.localSendTasks()
        precondition(queued.count == 1 && queued[0].phase == .queued && queued[0].needsAttention)
        precondition(store.taskDestinations([(pending, nil)])[pending]?.1 == pending)
        _ = await store.submitText(pending, confirmedRecipient: pending.threadID, using: receiver)
        precondition(store.localSendTasks().first?.phase == .needsReview)
        precondition(store.localSendTasks().first?.needsAttention == true)

        receiver.outcome = .accepted("1002")
        let local = store.enqueueText("好呀，我看看时间。", to: "demo_lin", now: now.addingTimeInterval(1))!
        _ = await store.submitText(local, confirmedRecipient: local.threadID, using: receiver)
        let sends = store.localSendTasks()
        let accepted = sends.first
        let original = MessageKey(threadID: "demo_lin", serverOrLocalID: "1002")
        precondition(accepted?.phase == .accepted && accepted?.needsAttention == false)
        precondition(accepted?.syncedKey == original && accepted?.awaitsSync == false)
        precondition(store.taskDestinations([(local, original)])[local]?.1 == original)
        precondition(store.taskDestinations([(pending, original)])[pending]?.1 == pending)
        precondition(store.taskDestinations([(MessageKey(threadID: "demo_yu", serverOrLocalID: "missing"), original)]).isEmpty)
        precondition(receiver.requests == 2)

        var journal = LocalDownloadJournal()
        let subject = LocalDownloadTask.Subject.media(.init(key: original, kind: .file))
        let first = journal.begin(subject, size: .exact(16), at: now)!
        precondition(journal.begin(subject, size: .exact(16)) == nil)
        precondition(journal.activeRows.first?.phase == .receiving(0, 16))
        journal.progress(first, bytes: 7)
        journal.progress(first, bytes: 4)
        journal.progress(first, bytes: 17)
        precondition(journal.activeRows.first?.phase == .receiving(7, 16))
        journal.progress(first, bytes: 16)
        precondition(journal.activeRows.first?.phase == .verifying && journal.recentRows.isEmpty)
        journal.finish(first, outcome: .cancelled, at: now)
        precondition(journal.recentRows.first?.phase == .cancelled)
        let retry = journal.begin(subject, size: nil, at: now)!
        precondition(journal.recentRows.isEmpty)
        journal.finish(first, outcome: .verified)
        precondition(journal.activeRows.first?.phase == .downloading)
        journal.finish(retry, outcome: .verified, at: now)
        precondition(journal.activeRows.isEmpty && journal.recentRows.first?.phase == .verified)
        precondition(journal.recentRows.first?.phase != .cached)
        journal = .init()
        precondition(journal.recentRows.isEmpty)
        await checkMediaProjection(at: now)
        await checkRetryScopes(at: now)
        await checkFailedTextRetry(at: now)
        print("Task center checks passed: exact download scope and atomic one-use retries of definite text failures.")
    }

    private static func checkReceiptLookup() async {
        let account = "fixture_account", peer = "receipt_peer", other = "another_peer"
        let disk = TaskInbox()
        let store = DemoStore(liveAccount: account, disk: disk)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "10", threadID: peer, body: "known contact", outgoing: false, timestamp: 1_799_999_999),
                .init(id: "11", threadID: other, body: "other contact", outgoing: false, timestamp: 1_799_999_999)
            ], deferred: [])
        }
        let body = "private content that lookup must not index"
        let original = store.enqueueText(body, to: peer, now: now)!
        let task = store.localSendReceipt(original)!
        let foreign = store.enqueueText("fixture", to: other, now: now)!
        let rows = store.localSendTasks()
        precondition(task.task.phase == .queued && task.serverID == nil && task.protocolClientID != 0)
        precondition(LocalSendLookup(task.operation.uppercased()).isExactOperation)
        precondition(rows.filter(LocalSendLookup(task.operation.uppercased()).matches).map(\.key) == [original])
        precondition(rows.filter(LocalSendLookup("  " + original.serverOrLocalID + "  ").matches).map(\.key) == [original])
        precondition(!LocalSendLookup(String(task.operation.prefix(12))).matches(task.task))
        precondition(LocalSendLookup(peer + " 文字").matches(task.task) && !LocalSendLookup(body).matches(task.task))
        precondition(store.localSendReceipt(.init(threadID: foreign.threadID, serverOrLocalID: original.serverOrLocalID)) == nil)
        var calls = 0
        let reject = KeywordForwardDriver(account: account) { _ in calls += 1; return .rejected }
        let sent = await store.submitText(original, confirmedRecipient: peer, using: reject)
        precondition(sent && calls == 1)
        let review = store.failedTextRetry(original)!
        let accept = KeywordForwardDriver(account: account) { _ in calls += 1; return .accepted("91") }
        let attempt = await store.submitReviewedTextRetry(review, confirmedRecipient: peer, permitted: { true },
                                                          using: accept, now: now.addingTimeInterval(1))
        guard case .attempt(let retry, .accepted) = attempt else { preconditionFailure("missing receipt") }
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let before = try! disk.load()
        let parent = reopened.localSendReceipt(original)!
        let child = reopened.localSendReceipt(retry)!
        precondition(parent.retry?.key == retry && parent.retry?.operation == child.operation && parent.serverID == nil)
        precondition(child.original?.key == original && child.original?.operation == parent.operation &&
                     child.serverID == "91" && child.task.awaitsSync && child.task.syncedKey == nil)
        precondition(calls == 2 && (try! disk.load()) == before)
        precondition(DemoStore(liveAccount: "foreign_account", disk: disk).localSendReceipt(original) == nil)

        let canonical = ChatMessage(id: "91", threadID: peer, body: body, outgoing: true, timestamp: 1_800_000_001)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [])
        }
        let synchronized = reopened.localSendReceipt(retry)!
        precondition(synchronized.task.syncedKey == canonical.key && !synchronized.task.awaitsSync)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [canonical.key])
        }
        let recalled = reopened.localSendReceipt(retry)!
        precondition(recalled.task.recalled && recalled.serverID == nil && recalled.task.syncedKey == nil)
        precondition(reopened.taskDestinations([(retry, canonical.key)])[retry] == nil && calls == 2)
        print("Send receipt checks passed: exact task lookup, account/recipient scope, local retry lineage, sync and recall.")
    }

    private static func checkFailedTextRetry(at now: Date) async {
        let account = "fixture_account", peer = "fixture_peer", other = "fixture_other"
        let disk = TaskInbox()
        let store = DemoStore(liveAccount: account, disk: disk)
        let source = ChatMessage(id: "123", threadID: peer, body: "Original quote", outgoing: false, timestamp: 103)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [source], deferred: [])
        }
        let queued = store.enqueueText("Original reply [微笑]", to: peer, quoting: source.key, now: now)!
        let never = KeywordForwardDriver(account: account) { _ in preconditionFailure("Unreviewed text reached the driver") }
        precondition(store.failedTextRetry(queued) == nil)
        let rejected = KeywordForwardDriver(account: account) { _ in .rejected }
        let first = await store.submitText(queued, confirmedRecipient: peer, using: rejected)
        precondition(first)
        let review = store.failedTextRetry(queued)!
        let baseline = try! disk.load()
        precondition(review.body == "Original reply [微笑]" && review.context.quote?.key == source.key)
        let crossThread = await store.submitReviewedTextRetry(review, confirmedRecipient: other, permitted: { true },
                                                             using: never, now: now)
        let revoked = await store.submitReviewedTextRetry(review, confirmedRecipient: peer, permitted: { false },
                                                          using: never, now: now)
        precondition(crossThread == .noLongerEligible && revoked == .noLongerEligible && (try! disk.load()) == baseline)
        disk.rejectWrites = true
        let couldNotSave = await store.submitReviewedTextRetry(review, confirmedRecipient: peer, permitted: { true },
                                                               using: never, now: now)
        disk.rejectWrites = false
        precondition(couldNotSave == .storageUnavailable && (try! disk.load()) == baseline && store.failedTextRetry(queued) == review)
        var calls = 0
        let retryDriver = KeywordForwardDriver(account: account) { intent in
            calls += 1
            precondition(intent.confirmedRecipient == peer && intent.body == review.body && intent.quote == review.context.quote)
            precondition(intent.delivery.operation != review.original.operation && intent.delivery.clientID != review.original.clientID)
            precondition(store.ownsTextRetry(intent, reviewed: review) && store.failedTextRetry(queued) == nil)
            let persisted = DemoStore(liveAccount: account, disk: disk)
            precondition(persisted.snapshot.messages.first(where: { $0.key == queued })?.delivery?.retryOperation == intent.delivery.operation)
            precondition(persisted.failedTextRetry(queued) == nil)
            let repeated = await store.submitReviewedTextRetry(review, confirmedRecipient: peer, permitted: { true },
                                                                using: never, now: now)
            precondition(repeated == .noLongerEligible)
            // Simulate a lost result write after the handoff. Neither the
            // failed parent nor the now-uncertain child may be retried.
            disk.rejectWrites = true
            return .accepted("124")
        }
        let attempt = await store.submitReviewedTextRetry(review, confirmedRecipient: peer, permitted: { true },
                                                          using: retryDriver, now: now)
        guard case .attempt(let retryKey, .needsReview) = attempt else { preconditionFailure("Missing uncertain retry") }
        disk.rejectWrites = false
        let after = DemoStore(liveAccount: account, disk: disk)
        precondition(calls == 1 && after.failedTextRetry(queued) == nil && after.failedTextRetry(retryKey) == nil)
        precondition(after.localSendTasks(in: peer).first(where: { $0.key == queued })?.retryRecorded == true)
        precondition(after.localSendTasks(in: peer).first(where: { $0.key == retryKey })?.phase == .needsReview)

        let missed = store.enqueueText("Unsubmitted quote", to: peer, quoting: source.key, now: now.addingTimeInterval(1))!
        let notSubmitted = KeywordForwardDriver(account: account) { _ in .notSubmitted }
        _ = await store.submitText(missed, confirmedRecipient: peer, using: notSubmitted)
        let oldQuote = store.failedTextRetry(missed)!
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [source.key])
        }
        precondition(store.failedTextRetry(missed) == nil)
        let stale = await store.submitReviewedTextRetry(oldQuote, confirmedRecipient: peer, permitted: { true },
                                                        using: never, now: now)
        precondition(stale == .noLongerEligible)
        let plain = store.enqueueText("Not submitted", to: peer, now: now.addingTimeInterval(2))!
        _ = await store.submitText(plain, confirmedRecipient: peer, using: notSubmitted)
        let ready = store.failedTextRetry(plain)!
        let final = KeywordForwardDriver(account: account) { intent in
            precondition(store.ownsTextRetry(intent, reviewed: ready))
            return .accepted("125")
        }
        let successful = await store.submitReviewedTextRetry(ready, confirmedRecipient: peer, permitted: { true }, using: final,
                                                             now: now.addingTimeInterval(2))
        guard case .attempt(let settled, .accepted) = successful else { preconditionFailure("Retry was not accepted") }
        precondition(store.failedTextRetry(plain) == nil && store.failedTextRetry(settled) == nil)
    }

    private static func checkRetryScopes(at now: Date) async {
        let peer = "fixture_peer"
        let store = DemoStore(liveAccount: "fixture_account", disk: TaskInbox())
        let picture = AttachedPicture(variants: [.thumbnail, .original], protectedPacket: Data([1, 2, 3]))
        let parent = ChatMessage(id: "501", threadID: peer, body: "reply", outgoing: false, timestamp: 105,
                                 quoteServerID: "499",
                                 embeddedQuote: .init(kind: .image, text: nil, truncated: false, image: picture))
        let voice = ChatMessage(id: "502", threadID: peer, body: "语音", outgoing: false, timestamp: 106,
                                attachedVoice: .init(durationMS: 500, protectedPacket: Data([5, 6, 7])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [parent, voice], deferred: [])
        }
        let lease = UUID()
        func review(_ subject: LocalDownloadTask.Subject, phase: LocalDownloadTask.Phase = .unavailable,
                    offered: Bool = false) -> LocalDownloadRetry? {
            .init(task: .init(id: subject, phase: phase, date: now), lease: lease, store: store, originalOffered: offered)
        }
        let thumb = LocalDownloadTask.Subject.attachment(parent.key, kind: .preview(.thumbnail), quoted: true)
        let nonQuote = LocalDownloadTask.Subject.attachment(parent.key, kind: .preview(.thumbnail), quoted: false)
        let original = LocalDownloadTask.Subject.attachment(parent.key, kind: .original, quoted: true)
        let notOffered = LocalDownloadTask.Subject.attachment(parent.key, kind: .preview(.standard), quoted: true)
        precondition(thumb != nonQuote && thumb.quoted && thumb.mcpVariant == .thumbnail)
        precondition(review(nonQuote) == nil && review(notOffered) == nil && review(original) == nil)
        precondition(review(original, offered: true)?.subject.mcpVariant == .originalImage)
        let retry = review(thumb)!
        precondition(retry.lease == lease && retry.sourceStillMatches(in: store))
        for phase: LocalDownloadTask.Phase in [.queued, .downloading, .verifying, .cached, .verified] {
            precondition(review(thumb, phase: phase) == nil)
        }
        precondition(review(thumb, phase: .cancelled) != nil && review(thumb, phase: .limited) != nil)
        let silk = LocalDownloadTask.Subject.encodedVoice(voice.key)
        let wav = LocalDownloadTask.Subject.media(.init(key: voice.key, kind: .voice))
        precondition(silk != wav && review(silk)?.subject.mcpVariant == .voiceEncoded && review(wav)?.subject.mcpVariant == .voice)
        precondition(review(.stickerPack("fixture_pack")) != nil && review(.stickerPack("../not_a_pack")) == nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [],
                  recalls: [.init(threadID: peer, serverOrLocalID: "499"), voice.key])
        }
        precondition(store.localReadMessage(parent.key, thread: peer) != nil)
        precondition(!retry.sourceStillMatches(in: store) && review(thumb) == nil && review(silk) == nil)
    }

    private static func checkMediaProjection(at now: Date) async {
        let disk = TaskInbox()
        let driver = FileReceiptFixture()
        let store = DemoStore(liveAccount: driver.account, disk: disk)
        let peer = "fixture_peer"
        let other = "fixture_other"
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false,
                  messages: [.init(id: "100", threadID: peer, body: "fixture", outgoing: false, timestamp: 99)],
                  deferred: [])
        }
        for (index, name) in ["exact.txt", "mismatch.txt", "incoming.txt"].enumerated() {
            let file = try! OutgoingFile(name: name, bytes: Data([1, 2, 3]))
            let sent = await store.sendFile(file, to: peer, confirmedRecipient: peer, using: driver,
                                            now: now.addingTimeInterval(Double(index)))
            precondition(sent)
        }
        let waiting = store.localSendTasks()
        precondition(waiting.count == 3 && waiting.allSatisfy(\.awaitsSync))
        let key = waiting[2].key
        let exact = MessageKey(threadID: peer, serverOrLocalID: "401")
        func fileRow(_ id: String, thread: String, name: String, outgoing: Bool = true) -> ChatMessage {
            .init(id: id, threadID: thread, body: "文件", outgoing: outgoing, timestamp: 105,
                  attachedFile: .init(name: name, byteCount: 3, protectedPacket: nil))
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false,
                  messages: [fileRow("401", thread: other, name: "exact.txt"),
                             fileRow("402", thread: peer, name: "different.txt"),
                             fileRow("403", thread: peer, name: "incoming.txt", outgoing: false)], deferred: [])
        }
        precondition(store.localSendTasks().allSatisfy(\.awaitsSync))
        precondition(store.taskDestinations([(key, nil)])[key]?.1 == key)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [fileRow("401", thread: peer, name: "exact.txt")], deferred: [])
        }
        let synced = store.localSendTasks().first { $0.key == key }
        precondition(synced?.syncedKey == exact && synced?.statusTitle == "已同步到会话")
        precondition(store.taskDestinations([(key, synced?.syncedKey)])[key]?.1 == exact)
        precondition(!store.history(peer).contains { $0.key == key })
        precondition(store.recallTarget(exact) != nil)

        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(reopened.localSendTasks().first { $0.key == key }?.syncedKey == exact)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], recalls: [exact])
        }
        let recalled = reopened.localSendTasks().first { $0.key == key }
        precondition(recalled?.recalled == true && recalled?.awaitsSync == false && recalled?.syncedKey == nil)
        precondition(reopened.taskDestinations([(key, nil)])[key] == nil && driver.requests == 3)
    }
}
