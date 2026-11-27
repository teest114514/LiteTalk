import Foundation

private final class VoiceRetryDisk: InboxPersistence {
    var data: Data?
    var failWrites = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@MainActor
private final class VoiceRetryFixture: VoiceSubmissionDriver {
    let account = "voice_owner"
    let store: DemoStore
    let disk: VoiceRetryDisk
    let outcomes: [TextSubmissionOutcome]
    var calls: [VoiceSubmission] = []
    init(store: DemoStore, disk: VoiceRetryDisk, outcomes: [TextSubmissionOutcome]) {
        self.store = store
        self.disk = disk
        self.outcomes = outcomes
    }
    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
        precondition(store.ownsPendingVoice(intent))
        precondition(persisted.messages.contains { $0.delivery == intent.delivery })
        precondition(!persisted.messages.contains { $0.attachedVoice?.protectedPacket != nil })
        precondition(intent.delivery.manualVoicePart?.noteDigest == MCPFileIdentity.digest(intent.voice.pcm))
        calls.append(intent)
        return outcomes[calls.count - 1]
    }
}

@main @MainActor
private enum VoiceRetryChecks {
    static func main() async throws {
        let disk = VoiceRetryDisk()
        let store = DemoStore(liveAccount: "voice_owner", disk: disk)
        let peer = "voice_peer"
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "45", threadID: peer, body: "fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        let now = Date()
        let pcm = Data(repeating: 17, count: 2 * (2 * OutgoingVoice.maxSamples + 3840))
        let recorded = try VoiceRecording(pcm: pcm)
        let initial = VoiceRetryFixture(store: store, disk: disk, outcomes: [.accepted("46"), .rejected])
        let first = await store.sendVoiceRecording(recorded, to: peer, confirmedRecipient: peer, using: initial, now: now)
        precondition(first == .stopped(confirmed: 1, total: 3, uncertain: false) && initial.calls.count == 2)
        let leaves = store.snapshot.messages.filter { $0.delivery?.manualVoicePart != nil }
        let review = store.failedVoiceRetry(leaves[1].key)!
        precondition(review.confirmed == 1 && review.remaining == 2 && store.failedVoiceRetry(leaves[2].key) == nil)
        precondition(disk.data!.range(of: Data(pcm.prefix(48).base64EncodedString().utf8)) == nil)
        precondition(store.voiceAudioForRetry(review).map(review.matches) == true)
        let reopened = DemoStore(liveAccount: initial.account, disk: disk)
        precondition(reopened.voiceAudioForRetry(review) == nil && reopened.failedVoiceRetry(leaves[1].key) == review)
        store.clearVoiceRetryAudio()
        precondition(store.voiceAudioForRetry(review) == nil)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try recorded.wav.write(to: url)
        let reselected = try await VoiceRetryAudio.read(url)
        precondition(review.matches(reselected))
        var differentBytes = pcm
        differentBytes[42] ^= 1
        let different = try VoiceRecording(pcm: differentBytes)
        let wrongAudio = try VoiceRetryAudio(different, notes: different.notes())
        let retry = VoiceRetryFixture(store: reopened, disk: disk, outcomes: [.accepted("47"), .accepted("48")])
        let bad = await reopened.resumeVoiceRecording(review, audio: wrongAudio, confirmedRecipient: peer, permitted: { true }, using: retry)
        let wrongRecipient = await reopened.resumeVoiceRecording(review, audio: reselected, confirmedRecipient: "another",
                                                                 permitted: { true }, using: retry)
        precondition(bad == .notStarted && wrongRecipient == .notStarted && retry.calls.isEmpty)
        let prior = disk.data
        disk.failWrites = true
        let failed = await reopened.resumeVoiceRecording(review, audio: reselected, confirmedRecipient: peer, permitted: { true }, using: retry)
        disk.failWrites = false
        precondition(failed == .notStarted && disk.data == prior && retry.calls.isEmpty)
        let resumed = await reopened.resumeVoiceRecording(review, audio: reselected, confirmedRecipient: peer, permitted: { true }, using: retry)
        precondition(resumed == .complete(3) && retry.calls.map { $0.part?.index } == [2, 3])
        precondition(Set(retry.calls.map { $0.delivery.operation }).isDisjoint(with: Set(leaves.compactMap { $0.delivery?.operation })))
        precondition(reopened.failedVoiceRetry(leaves[1].key) == nil && reopened.voiceAudioForRetry(review) == nil)
        precondition(reopened.snapshot.messages.first { $0.key == leaves[0].key }?.delivery == leaves[0].delivery)
        precondition(reopened.snapshot.messages.first { $0.key == leaves[1].key }?.delivery?.retryOperation != nil)

        let ambiguous = VoiceRetryFixture(store: reopened, disk: disk, outcomes: [.needsReview])
        let uncertain = await reopened.sendVoiceRecording(recorded, to: peer, confirmedRecipient: peer, using: ambiguous)
        precondition(uncertain == .stopped(confirmed: 0, total: 3, uncertain: true))
        let new = reopened.snapshot.messages.suffix(3)
        precondition(new.allSatisfy { reopened.failedVoiceRetry($0.key) == nil })
        print("Voice retry checks passed: exact source binding, suffix-only send, atomic writes, and uncertain-stop behavior.")
    }
}
