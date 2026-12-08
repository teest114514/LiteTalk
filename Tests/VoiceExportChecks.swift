import Foundation

private final class VoiceExportDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main @MainActor
private enum VoiceExportChecks {
    static func main() async throws {
        let wav = VoiceWave.wrap(Data(repeating: 1, count: 3200))
        // Synthetic framed bytes only: the Rust transport, not this test,
        // validates actual service-provided SILK before the staging boundary.
        let encoded = Data("#!SILK_V3".utf8) + Data([1, 0, 0])
        let preview = try await VoiceExportFormat.wav.stageNativeBytes(wav)
        let original = try await VoiceExportFormat.silk.stageNativeBytes(encoded)
        precondition(preview.ready && original.ready && preview.id != original.id)
        precondition(preview.url.pathExtension == "wav" && original.url.pathExtension == "silk")
        let savedWAV = try Data(contentsOf: preview.url), savedSILK = try Data(contentsOf: original.url)
        precondition(savedWAV == wav && savedSILK == encoded)
        let disguisedSILK = try? await VoiceExportFormat.wav.stageNativeBytes(encoded)
        let disguisedWAV = try? await VoiceExportFormat.silk.stageNativeBytes(wav)
        let oversized = try? await VoiceExportFormat.silk.stageNativeBytes(
            encoded + Data(repeating: 0, count: VoiceWave.maxEncodedBytes))
        precondition(disguisedSILK == nil && disguisedWAV == nil && oversized == nil)
        try Data([1]).write(to: preview.url)
        precondition(!preview.ready) // Length changed; cannot hand off to Files.

        let peer = "fixture_peer", account = "fixture_self"
        let incoming = ChatMessage(id: "42", threadID: peer, body: "语音", outgoing: false, timestamp: 105,
                                   attachedVoice: .init(durationMS: 100, protectedPacket: Data([1, 2, 3])))
        let unreadable = ChatMessage(id: "43", threadID: peer, body: "语音", outgoing: false, timestamp: 107,
                                     attachedVoice: .init(durationMS: 100, protectedPacket: nil))
        let disk = VoiceExportDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming, unreadable], deferred: [])
        }
        let baseline = disk.bytes
        let source = VoiceExportSource(key: incoming.key, store: store)!
        precondition(source.isCurrent(in: store) && disk.bytes == baseline && store.unread(in: peer) == 2)
        precondition(VoiceExportSource(key: unreadable.key, store: store) == nil)
        let other = DemoStore(liveAccount: "fixture_other", disk: VoiceExportDisk())
        await other.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        precondition(!source.isCurrent(in: other))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [incoming.key])
        }
        precondition(!source.isCurrent(in: store) && VoiceExportSource(key: incoming.key, store: store) == nil)
        print("Voice export checks passed: exact WAV/SILK copies, private staging, and account/recall isolation.")
    }
}
