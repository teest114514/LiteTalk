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
        let text = receipt(phase: .accepted, serverID: "8100")
        let sparse = projected("8100", body: "")
        let (sparseStore, _) = try load([text, sparse])
        precondition(sparseStore.history(peer).map(\.body) == [text.body])

        let voiceID = "8101"
        let stamp = receipt(phase: .accepted, serverID: voiceID)
        let localVoice = ChatMessage(id: stamp.id, threadID: peer, body: "语音", outgoing: true,
            timestamp: stamp.timestamp, delivery: stamp.delivery,
            attachedVoice: .init(durationMS: 200, protectedPacket: nil))
        let echoedVoice = ChatMessage(id: voiceID, threadID: peer, body: "语音", outgoing: true,
            timestamp: stamp.timestamp, attachedVoice: localVoice.attachedVoice)
        let (voiceStore, _) = try load([localVoice, echoedVoice])
        precondition(voiceStore.history(peer).map(\.key) == [echoedVoice.key])
        let source = voiceStore.sentMediaReference(for: echoedVoice)!
        precondition(voiceStore.sentMediaReference(for: localVoice) == source && voiceStore.permitsSentMedia(source))
        let wrong = SentMediaReference(account: "other", key: source.key, operation: source.operation,
                                       kind: source.kind, filename: source.filename)
        precondition(!voiceStore.permitsSentMedia(wrong))
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = AccountMediaCache(root: cacheRoot)
        let sample = try OutgoingVoice(pcm: Data(repeating: 0, count: OutgoingVoice.minSamples * 2))
        await SentMediaSource.voice(sample).cache(at: source, in: cache)
        let wav = await cache.load(source.slot(), format: "voice", maximum: VoiceWave.maxBytes)
        precondition(wav == sample.wav)
        let download = AccountMediaCache.Slot(account: account, key: source.key, variant: "downloaded",
                                              packet: Data([12]))
        let otherAccount = AccountMediaCache.Slot(account: "other", key: source.key, variant: "downloaded",
                                                  packet: Data([12]))
        await cache.save(download, data: sample.wav, format: "voice")
        await cache.save(otherAccount, data: sample.wav, format: "voice")
        let cleaned = await cache.clear(account: account, preserving: voiceStore.retainedSentMediaSlots())
        let kept = await cache.load(source.slot(), format: "voice", maximum: VoiceWave.maxBytes)
        let dropped = await cache.load(download, format: "voice", maximum: VoiceWave.maxBytes)
        let otherKept = await cache.load(otherAccount, format: "voice", maximum: VoiceWave.maxBytes)
        precondition(cleaned && kept == sample.wav && dropped == nil && otherKept == sample.wav)
        await voiceStore.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [], deferred: [], recalls: [echoedVoice.key])
        }
        precondition(!voiceStore.permitsSentMedia(source))

        precondition(MessageInboxTitle.text(unread: 3, reconnecting: true) == "正在重连")
        precondition(MessageInboxTitle.text(unread: 0, reconnecting: false) == "消息")
        precondition(MessageInboxTitle.text(unread: 3, reconnecting: false) == "消息（3）")
        print("Send capacity and inbox checks passed: exact sent projection, private media cache, recall, and unread title.")
    }
}
