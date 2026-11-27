import Foundation

private final class CapacityDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class CapacityVoiceDriver: VoiceSubmissionDriver {
    let account = "capacity_fixture"
    let store: DemoStore
    var attempts = 0

    init(store: DemoStore) { self.store = store }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        attempts += 1
        precondition(intent.confirmedRecipient == "peer")
        precondition(store.occupiedSendSlots == DemoStore.sendSlotLimit)
        precondition(store.enqueueText("must not consume reserved capacity", to: "peer") == nil)
        return .notSubmitted
    }
}

@main
private enum SendCapacityChecks {
    @MainActor
    static func main() async throws {
        let account = "capacity_fixture"
        let epoch: UInt32 = 1_700_000_000
        let clock = Date(timeIntervalSince1970: Double(epoch))
        let peer = "peer"
        var attempts = Set<UInt32>()
        var ordinal = 0
        func receipt(phase: DeliveryPhase, serverID: String? = nil) -> ChatMessage {
            while true {
                ordinal += 1
                let operation = String(format: "d0c0130f-0000-4000-8000-%012d", ordinal)
                let id = TextDelivery.protocolID(for: operation)
                if id == 0 || !attempts.insert(id).inserted { continue }
                let delivery = TextDelivery(operation: operation, clientID: id, createdAt: epoch, account: account,
                                            recipient: peer, phase: phase, serverID: serverID)
                return .init(id: "local-" + operation, threadID: peer, body: "fixture", outgoing: true,
                             timestamp: Double(epoch), delivery: delivery)
            }
        }
        func projected(_ id: String, to thread: String = "peer", body: String = "fixture",
                       outgoing: Bool = true) -> ChatMessage {
            .init(id: id, threadID: thread, body: body, outgoing: outgoing, timestamp: Double(epoch))
        }
        func load(_ rows: [ChatMessage]) throws -> (DemoStore, CapacityDisk) {
            let disk = CapacityDisk()
            var snapshot = InboxSnapshot(account: account)
            snapshot.messages = rows
            try disk.save(JSONEncoder().encode(snapshot))
            let store = DemoStore(liveAccount: account, disk: disk)
            precondition(store.hasOpenLiveInbox)
            return (store, disk)
        }

        let limit = DemoStore.sendSlotLimit
        let confirmedRows = (1...limit).flatMap { n -> [ChatMessage] in
            let id = String(1000 + n)
            return [receipt(phase: .accepted, serverID: id), projected(id)]
        }
        let (settled, disk) = try load(confirmedRows)
        precondition(settled.occupiedSendSlots == 0 && settled.localSendTasks().count == limit)
        let first = confirmedRows[1].key
        precondition(settled.recallTarget(first) != nil)
        precondition(settled.enqueueText("a new approved draft", to: peer, now: clock) != nil)
        precondition(settled.snapshot.messages.count == confirmedRows.count + 1)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.recallTarget(first) == settled.recallTarget(first) && reopened.occupiedSendSlots == 1)

        let awaiting = receipt(phase: .accepted, serverID: "201")
        let mismatched = receipt(phase: .accepted, serverID: "202")
        let incoming = receipt(phase: .accepted, serverID: "203")
        let queued = receipt(phase: .queued)
        let ambiguous = (0..<(limit - 4)).map { _ in receipt(phase: .needsReview) }
        let (busy, _) = try load(ambiguous + [
            awaiting, mismatched, incoming, queued,
            projected("201", to: "other_peer"), projected("202", body: "different"),
            projected("203", outgoing: false),
        ])
        precondition(busy.occupiedSendSlots == limit && busy.enqueueText("blocked", to: peer) == nil)
        let cancellation = busy.queuedTextCancellation(queued.key, in: peer)!
        precondition(busy.cancelQueuedText(cancellation, confirmedThread: peer) == .cancelled)
        precondition(busy.occupiedSendSlots == limit - 1)
        let voice = try VoiceRecording(pcm: Data(repeating: 0, count: (OutgoingVoice.maxSamples + 32) * 2))
        let driver = CapacityVoiceDriver(store: busy)
        let blocked = await busy.sendVoiceRecording(voice, to: peer, confirmedRecipient: peer, using: driver)
        precondition(blocked == .notStarted && driver.attempts == 0)
        await busy.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [projected("201")], deferred: [])
        }
        precondition(busy.occupiedSendSlots == limit - 2)
        let stopped = await busy.sendVoiceRecording(voice, to: peer, confirmedRecipient: peer, using: driver)
        precondition(stopped == .stopped(confirmed: 0, total: 2, uncertain: false) && driver.attempts == 1)
        precondition(busy.occupiedSendSlots == limit - 2 && busy.recallTarget(projected("201").key) != nil)
        precondition(busy.localSendTasks().contains { $0.key == awaiting.key && $0.syncedKey == projected("201").key })
        precondition(busy.localSendTasks().contains { $0.key == queued.key && $0.phase == .cancelled })
        print("Send capacity checks passed: synced receipts retain recall, near matches keep capacity occupied, and voice parts reserve slots.")
    }
}
