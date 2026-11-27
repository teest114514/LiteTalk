import Foundation

private final class RecallDisk: InboxPersistence {
    var bytes: Data?
    var fail = false
    var refuseNewSnapshots = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if fail { throw CocoaError(.fileWriteNoPermission) }
        if refuseNewSnapshots,
           try JSONDecoder().decode(InboxSnapshot.self, from: data).localRecallHistory?.entries.isEmpty == false {
            throw InboxError.overLimit
        }
        bytes = data
    }
}

@MainActor
private final class ReceiptDriver: TextSubmissionDriver, RecallDriver {
    let account: String
    let disk: RecallDisk
    var acceptedID = "18446744073709551613"
    var outcome: RecallOutcome = .accepted
    var calls = 0
    var failAfterReceipt = false

    init(disk: RecallDisk, account: String = "fixture_self") { self.disk = disk; self.account = account }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { .accepted(acceptedID) }

    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome {
        calls += 1
        let before = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        precondition(target.key.threadID == confirmedThread && target.source.account == account)
        precondition(before.recallAttempts?.contains(.init(key: target.key,
                    sourceOperation: target.source.operation, phase: .submitting)) == true)
        precondition(before.messages.contains { $0.isLocal && $0.serviceKey == target.key && $0.delivery == target.source })
        if failAfterReceipt { disk.fail = true }
        return outcome
    }
}

@MainActor
@main
private enum RecallChecks {
    static func main() async {
        let disk = RecallDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let driver = ReceiptDriver(disk: disk)
        let unproven = ChatMessage(id: "5", threadID: "peer", body: "from a different client", outgoing: true, timestamp: 3)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [unproven], deferred: [])
        }
        let local = await sent("secret in chat", to: "peer", store: store, driver: driver)
        let exact = driver.acceptedID
        let foreign = ChatMessage(id: exact, threadID: "other", body: "unrelated", outgoing: false, timestamp: 2)
        let synced = ChatMessage(id: exact, threadID: "peer", body: "secret in chat", outgoing: true, timestamp: 4)
        let reply = ChatMessage(id: "6", threadID: "peer", body: "a reply", outgoing: false, timestamp: 5, quoteServerID: exact)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [foreign, synced, reply], deferred: [])
        }
        precondition(store.history("peer").allSatisfy { $0.key != local })
        precondition(store.recallTarget(foreign.key) == nil && store.recallTarget(unproven.key) == nil)
        let target = store.recallTarget(synced.key)!
        precondition(target.key == synced.key && target.source.serverID == exact)
        let wrongThread = await store.requestRecall(target, from: synced.key, confirmedThread: "other", using: driver)
        let otherAccount = await store.requestRecall(target, from: synced.key, confirmedThread: "peer",
            using: ReceiptDriver(disk: disk, account: "foreign"))
        disk.fail = true
        let refusedWrite = await store.requestRecall(target, from: synced.key, confirmedThread: "peer", using: driver)
        disk.fail = false
        precondition(wrongThread == .notSubmitted && otherAccount == .notSubmitted &&
                     refusedWrite == .notSubmitted && driver.calls == 0)

        let accepted = await store.requestRecall(target, from: synced.key, confirmedThread: "peer", using: driver)
        precondition(accepted == .accepted && driver.calls == 1)
        precondition(store.isRecalled(synced.key) && store.preview(for: reply) == .recalled)
        precondition(store.history("other").first == foreign)
        precondition(store.history("peer").filter { $0.serviceKey == synced.key }.map(\.body) == ["消息已撤回"])
        precondition(String(decoding: disk.bytes!, as: UTF8.self).contains("secret in chat") == false)
        precondition(DemoStore(liveAccount: "fixture_self", disk: disk).isRecalled(synced.key))

        driver.acceptedID = "7"
        driver.outcome = .needsReview
        let next = await sent("uncertain", to: "peer", store: store, driver: driver)
        let pending = store.recallTarget(next)!
        let unknown = await store.requestRecall(pending, from: next, confirmedThread: "peer", using: driver)
        precondition(unknown == .needsReview && driver.calls == 2 && !store.isRecalled(pending.key))
        let reopened = DemoStore(liveAccount: driver.account, disk: disk)
        let duplicate = await reopened.requestRecall(pending, from: next, confirmedThread: "peer", using: driver)
        precondition(duplicate == .notSubmitted && driver.calls == 2 && reopened.displayRecall(pending.key) == .needsReview)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [pending.key])
        }
        precondition(reopened.isRecalled(pending.key) && reopened.displayRecall(pending.key) == nil)

        driver.acceptedID = "8"
        driver.outcome = .accepted
        driver.failAfterReceipt = true
        let last = await sent("crash after receipt", to: "peer", store: reopened, driver: driver)
        let lastTarget = reopened.recallTarget(last)!
        let lastOutcome = await reopened.requestRecall(lastTarget, from: last, confirmedThread: "peer", using: driver)
        precondition(lastOutcome == .accepted && reopened.isRecalled(lastTarget.key))
        disk.fail = false
        let crashed = DemoStore(liveAccount: driver.account, disk: disk)
        precondition(crashed.displayRecall(lastTarget.key) == .needsReview && crashed.recallTarget(last) == nil)
        await checkLocalSnapshots()
        print("Recall checks passed: redaction, exact scope, opt-in snapshots, replay, and storage failure.")
    }

    private static func checkLocalSnapshots() async {
        let disk = RecallDisk()
        let account = "fixture_self", peer = "snapshot_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        let early = ChatMessage(id: "10", threadID: peer, body: "legacy secret", outgoing: false, timestamp: 100)
        let original = ChatMessage(id: "11", threadID: peer, body: "private original", outgoing: false, timestamp: 101)
        let image = ChatMessage(id: "12", threadID: peer, body: "图片", outgoing: false, timestamp: 102,
                                attachedImage: .init(variants: [.standard], protectedPacket: Data([1, 2, 3])))
        let other = ChatMessage(id: "11", threadID: "other", body: "other conversation", outgoing: false, timestamp: 101)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [early, original, image, other], deferred: [])
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [early.key])
        }
        precondition(!store.localRecallHistoryEnabled && store.localRecallSnapshots().isEmpty)
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains(early.body))

        disk.fail = true
        precondition(!store.setLocalRecallHistory(enabled: true) && !store.localRecallHistoryEnabled)
        disk.fail = false
        precondition(store.setLocalRecallHistory(enabled: true) && store.localRecallSnapshots().isEmpty)
        let receivedTooLate = ChatMessage(id: "13", threadID: peer, body: "not previously retained", outgoing: false, timestamp: 103)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [receivedTooLate], deferred: [],
                  recalls: [early.key, original.key, image.key, receivedTooLate.key])
        }
        let log = store.localRecallSnapshots()
        precondition(log.count == 2 && log.map(\.id) == [image.key, original.key])
        precondition(log[0].kind == .photo && log[0].text == nil && log[1].text == original.body)
        precondition(store.history("other").first == other && store.localRecallSnapshot(other.key) == nil)
        precondition(store.history(peer).filter { store.isRecalled($0.serviceKey) }.allSatisfy { $0.body == "消息已撤回" })
        precondition(store.localArchiveRows(in: [peer]).allSatisfy { $0.key != original.key && $0.key != image.key })
        precondition(store.inboxSearch(original.body, scope: .messages, messageCategories: [], messageLimit: 24).messages.isEmpty)
        precondition(store.localReadMessage(original.key, thread: peer) == nil && store.picture(for: image.key) == nil)
        let saved = String(decoding: disk.bytes!, as: UTF8.self)
        precondition(saved.contains(original.body) && !saved.contains("protectedPacket") && !saved.contains(receivedTooLate.body))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.localRecallSnapshots() == log)
        precondition(DemoStore(liveAccount: "unrelated", disk: disk).localRecallSnapshots().isEmpty)

        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [original], deferred: [], recalls: [original.key])
        }
        precondition(reopened.localRecallSnapshots() == log)
        disk.fail = true
        precondition(!reopened.setLocalRecallHistory(enabled: false) && reopened.localRecallSnapshots() == log)
        disk.fail = false
        precondition(reopened.clearLocalRecallHistory() && reopened.localRecallHistoryEnabled)
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains(original.body))

        let nearlyFull = ChatMessage(id: "14", threadID: peer, body: "cannot save optional data", outgoing: false, timestamp: 104)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [5], hasMore: false, messages: [nearlyFull], deferred: [])
        }
        disk.refuseNewSnapshots = true
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [6], hasMore: false, messages: [], deferred: [], recalls: [nearlyFull.key])
        }
        disk.refuseNewSnapshots = false
        precondition(reopened.snapshot.cursor == [6] && reopened.isRecalled(nearlyFull.key) &&
                     reopened.localRecallHistoryEnabled && reopened.localRecallSnapshots().isEmpty)

        let driver = ReceiptDriver(disk: disk)
        let local = await sent("my previously sent text", to: peer, store: reopened, driver: driver)
        let target = reopened.recallTarget(local)!
        let outcome = await reopened.requestRecall(target, from: local, confirmedThread: peer, using: driver)
        precondition(outcome == .accepted && reopened.localRecallSnapshot(target.key)?.outgoing == true)
        precondition(reopened.setLocalRecallHistory(enabled: false) && reopened.isRecalled(target.key))
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains("my previously sent text"))

        var bounded = LocalRecallSnapshotLog()
        let old = (1...300).map {
            ChatMessage(id: String($0), threadID: peer, body: "样本" + String($0), outgoing: false, timestamp: TimeInterval($0))
        }
        let oldKeys = Set(old.map(\.key))
        bounded.record(old, keys: oldKeys)
        precondition(bounded.validates(recalled: oldKeys) && bounded.entries.count == LocalRecallSnapshotLog.capacity &&
                     bounded.entries.first?.id == old[44].key)
        let oversized = ChatMessage(id: "301", threadID: peer, body: String(repeating: "字", count: 2000),
                                    outgoing: false, timestamp: 301)
        bounded.record([oversized], keys: [oversized.key])
        precondition(bounded.entries.last?.shortened == true && bounded.validates(recalled: oldKeys.union([oversized.key])))
    }

    private static func sent(_ body: String, to peer: String, store: DemoStore, driver: ReceiptDriver) async -> MessageKey {
        let key = store.enqueueText(body, to: peer)!
        let submitted = await store.submitText(key, confirmedRecipient: peer, using: driver)
        precondition(submitted)
        return key
    }
}
