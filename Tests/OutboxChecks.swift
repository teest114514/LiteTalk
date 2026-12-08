import Foundation

private final class SendDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }

    func record(_ key: MessageKey) -> TextDelivery? {
        guard let bytes, let snapshot = try? JSONDecoder().decode(InboxSnapshot.self, from: bytes) else {
            return nil
        }
        return snapshot.messages.first(where: { $0.key == key })?.delivery
    }
}

@MainActor
private final class RecordingDriver: TextSubmissionDriver {
    let account: String
    let disk: SendDisk
    var outcome: TextSubmissionOutcome
    var attempts = 0
    var failReceiptWrite = false
    var whileSubmitting: (() -> Void)?

    init(account: String = "demo_self", disk: SendDisk, outcome: TextSubmissionOutcome) {
        self.account = account
        self.disk = disk
        self.outcome = outcome
    }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        attempts += 1
        let key = MessageKey(threadID: intent.delivery.recipient, serverOrLocalID: "local-" + intent.delivery.operation)
        precondition(disk.record(key) == intent.delivery && intent.delivery.phase == .submitting)
        precondition(intent.confirmedRecipient == intent.delivery.recipient)
        whileSubmitting?()
        if failReceiptWrite { disk.rejectWrites = true }
        return outcome
    }
}

@MainActor
@main
private enum OutboxChecks {
    static func main() async {
        let disk = SendDisk()
        let store = DemoStore(source: FixturePacketSource(), disk: disk)
        let clock = Date(timeIntervalSince1970: 1_795_655_000)
        let peer = "demo_yu"
        let fixture = RecordingDriver(disk: disk, outcome: .simulated)
        precondition(store.enqueueText("hello", to: "missing", now: clock) == nil)
        disk.rejectWrites = true
        precondition(store.enqueueText("hello", to: peer, now: clock) == nil)
        disk.rejectWrites = false
        let key = store.enqueueText(" 文本 ", to: peer, now: clock)!
        let queued = disk.record(key)!
        precondition(queued.phase == .queued && queued.createdAt == UInt32(clock.timeIntervalSince1970))
        precondition(queued.clientID == TextDelivery.protocolID(for: queued.operation))

        let wrongAccount = RecordingDriver(account: "other", disk: disk, outcome: .simulated)
        let mismatch = await store.submitText(key, confirmedRecipient: peer, using: wrongAccount)
        let wrongThread = await store.submitText(key, confirmedRecipient: "demo_lin", using: fixture)
        precondition(!mismatch && !wrongThread && wrongAccount.attempts == 0 && fixture.attempts == 0)

        disk.rejectWrites = true
        let writingFailed = await store.submitText(key, confirmedRecipient: peer, using: fixture)
        precondition(!writingFailed && fixture.attempts == 0 && disk.record(key)?.phase == .queued)
        disk.rejectWrites = false
        let submitted = await store.submitText(key, confirmedRecipient: peer, using: fixture)
        let duplicate = await store.submitText(key, confirmedRecipient: peer, using: fixture)
        precondition(submitted && !duplicate && fixture.attempts == 1 && disk.record(key)?.phase == .simulated)

        fixture.failReceiptWrite = true
        let ambiguous = store.enqueueText("ambiguous", to: peer, now: clock)!
        let beforeSubmission = store.queuedTextCancellation(ambiguous, in: peer)!
        fixture.whileSubmitting = {
            precondition(store.cancelQueuedText(beforeSubmission, confirmedThread: peer) == .noLongerQueued)
        }
        let interrupted = await store.submitText(ambiguous, confirmedRecipient: peer, using: fixture)
        fixture.whileSubmitting = nil
        precondition(!interrupted && fixture.attempts == 2 && disk.record(ambiguous)?.phase == .submitting)
        let shown = store.snapshot.messages.first { $0.key == ambiguous }!
        precondition(store.displayPhase(shown) == .needsReview)
        disk.rejectWrites = false
        fixture.failReceiptWrite = false
        let reopened = DemoStore(source: FixturePacketSource(), disk: disk)
        precondition(disk.record(ambiguous)?.phase == .needsReview)
        precondition(reopened.cancelQueuedText(beforeSubmission, confirmedThread: peer) == .noLongerQueued)
        let replay = await reopened.submitText(ambiguous, confirmedRecipient: peer, using: fixture)
        precondition(!replay && fixture.attempts == 2)

        let native = RecordingDriver(disk: disk, outcome: .accepted("1002"))
        let correlated = reopened.enqueueText("好呀，我看看时间。", to: "demo_lin", now: clock)!
        let returned = await reopened.submitText(correlated, confirmedRecipient: "demo_lin", using: native)
        precondition(returned && disk.record(correlated)?.serverID == "1002")
        precondition(reopened.history("demo_lin").filter { $0.body == "好呀，我看看时间。" }.count == 1)

        let corruptReceipt = reopened.enqueueText("invalid receipt", to: peer, now: clock)!
        native.outcome = .accepted("+008")
        _ = await reopened.submitText(corruptReceipt, confirmedRecipient: peer, using: native)
        precondition(disk.record(corruptReceipt)?.phase == .needsReview)
        reopened.reset()
        precondition(disk.record(ambiguous)?.phase == .needsReview && disk.record(key) == nil)
        await checkQueuedCancellation(clock)
        print("Outbox checks passed: durable cancellation, scope, in-flight guard, duplicate suppression, disk failure, and recovery.")
    }

    private static func checkQueuedCancellation(_ clock: Date) async {
        let disk = SendDisk()
        let store = DemoStore(liveAccount: "cancellation_fixture", disk: disk)
        let thread = "selected_peer"
        let incoming = ChatMessage(id: "901", threadID: thread, body: "synthetic", outgoing: false, timestamp: 600)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        let original = store.enqueueText("not sent", to: thread, now: clock)!
        let sibling = store.enqueueText("leave this task alone", to: thread, now: clock)!
        let target = store.queuedTextCancellation(original, in: thread)!
        let readOnlyBaseline = disk.bytes
        precondition(store.queuedTextCancellation(original, in: "other_peer") == nil)
        precondition(store.cancelQueuedText(target, confirmedThread: "other_peer") == .noLongerQueued)
        // Same row ID and recipient are insufficient if its account differs.
        let intent = target.delivery
        let forged = QueuedTextCancellation(key: original, delivery: .init(
            operation: intent.operation, clientID: intent.clientID, createdAt: intent.createdAt,
            account: "other_account", recipient: intent.recipient
        ))
        precondition(store.cancelQueuedText(forged, confirmedThread: thread) == .noLongerQueued)
        precondition(disk.bytes == readOnlyBaseline)
        disk.rejectWrites = true
        precondition(store.cancelQueuedText(target, confirmedThread: thread) == .storageUnavailable)
        precondition(store.queuedTextCancellation(original, in: thread) == target && disk.bytes == readOnlyBaseline)
        disk.rejectWrites = false
        precondition(store.cancelQueuedText(target, confirmedThread: thread) == .cancelled)
        precondition(store.cancelQueuedText(target, confirmedThread: thread) == .noLongerQueued)
        precondition(disk.record(original)?.phase == .cancelled && disk.record(original)?.serverID == nil)
        precondition(disk.record(sibling)?.phase == .queued)
        let restarted = DemoStore(liveAccount: intent.account, disk: disk)
        let driver = RecordingDriver(account: intent.account, disk: disk, outcome: .accepted("902"))
        let submitted = await restarted.submitText(original, confirmedRecipient: thread, using: driver)
        precondition(!submitted && driver.attempts == 0)
        let cancelled = restarted.localSendTasks().first { $0.key == original }
        precondition(cancelled?.phase == .cancelled && cancelled?.needsAttention == false)
        precondition(restarted.recallTarget(original) == nil)
        precondition(restarted.history(thread).first { $0.key == original }?.body == "not sent")
    }
}
