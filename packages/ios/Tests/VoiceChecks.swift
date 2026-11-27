import AVFoundation
import Foundation

private final class VoiceDisk: InboxPersistence {
    var bytes: Data?
    var denyWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denyWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class NoteDriver: VoiceSubmissionDriver {
    let account: String
    let disk: VoiceDisk
    var calls = 0
    var failReceipt = false

    init(account: String, disk: VoiceDisk) {
        self.account = account
        self.disk = disk
    }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        calls += 1
        let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let row = snapshot.messages.first { $0.delivery == intent.delivery }
        precondition(intent.delivery.phase == .submitting && intent.delivery.recipient == intent.confirmedRecipient)
        precondition(row?.attachedVoice?.durationMS == intent.voice.durationMS)
        precondition(row?.attachedVoice?.protectedPacket == nil)
        precondition(disk.bytes!.range(of: Data(intent.voice.pcm.base64EncodedString().prefix(128).utf8)) == nil)
        if failReceipt { disk.denyWrites = true }
        return .accepted("83")
    }
}

@MainActor
private final class BatchDriver: VoiceSubmissionDriver {
    let account = "voice_fixture"
    let disk: VoiceDisk
    let inbox: DemoStore
    let failingPart: Int?
    private(set) var calls: [VoiceSubmission] = []

    init(disk: VoiceDisk, inbox: DemoStore, failingPart: Int? = nil) {
        self.disk = disk
        self.inbox = inbox
        self.failingPart = failingPart
    }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        precondition(inbox.ownsPendingVoice(intent))
        calls.append(intent)
        let state = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
        let rows = state.messages.filter { $0.attachedVoice?.localPart?.sequence == intent.part?.sequence }
        precondition(intent.part?.index == calls.count && rows.count == intent.part?.count)
        precondition(rows.filter { $0.delivery?.phase == .submitting }.count == 1)
        precondition(rows.first { $0.delivery == intent.delivery }?.attachedVoice?.protectedPacket == nil)
        precondition(disk.bytes!.range(of: Data(intent.voice.pcm.prefix(48).base64EncodedString().utf8)) == nil)
        if calls.count == failingPart { return .needsReview }
        return .accepted(String(800 + calls.count))
    }
}

@MainActor
@main
private enum VoiceChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--audio-import-only") {
            try await checksAudioImport()
            return
        }
        if CommandLine.arguments.contains("--long-voice-only") {
            try await checksLongVoice()
            return
        }
        let demo = DemoStore(source: FixturePacketSource(), disk: VoiceDisk())
        demo.refresh()
        let example = MessageKey(threadID: "demo_notes", serverOrLocalID: "1015")
        let decoded = try demo.demoVoice(for: example)
        precondition(VoiceWave.accepts(decoded) && demo.voice(for: example)?.durationMS == 800)
        precondition(!VoiceWave.accepts(decoded.dropLast()))
        var altered = decoded
        altered[24] = 0x99
        precondition(!VoiceWave.accepts(altered))
        let elsewhere = MessageKey(threadID: "demo_lin", serverOrLocalID: "1015")
        precondition((try? demo.demoVoice(for: elsewhere)) == nil)
        // Loading the decoded data is deterministic; do not play any audio on the host.
        let preview = try AVAudioPlayer(data: decoded, fileTypeHint: AVFileType.wav.rawValue)
        precondition(abs(preview.duration - 0.8) < 0.02 && preview.numberOfChannels == 1)
        let captured = try readSynthesizedCAF(Data(decoded.dropFirst(44)))
        precondition(VoiceWave.accepts(captured.wav) && captured.durationMS == 800)
        precondition((try? OutgoingVoice(pcm: Data(repeating: 1, count: 100))) == nil)

        let disk = VoiceDisk()
        let inbox = DemoStore(liveAccount: "voice_fixture", disk: disk)
        let voice = AttachedVoice(durationMS: 800, protectedPacket: Data([10, 20]))
        let incoming = ChatMessage(id: "81", threadID: "peer", body: "语音", outgoing: false,
                                   timestamp: 1_700_000_000, attachedVoice: voice)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        precondition(inbox.voice(for: incoming.key) == voice && inbox.quoteOriginal(incoming.key) == nil)
        precondition(DemoStore(liveAccount: "other", disk: disk).voice(for: incoming.key) == nil)
        let driver = NoteDriver(account: "voice_fixture", disk: disk)
        let foreign = NoteDriver(account: "elsewhere", disk: disk)
        let wrongThread = await inbox.sendVoice(captured, to: "peer", confirmedRecipient: "other", using: driver)
        let wrongAccount = await inbox.sendVoice(captured, to: "peer", confirmedRecipient: "peer", using: foreign)
        precondition(!wrongThread && !wrongAccount && driver.calls == 0 && foreign.calls == 0)
        disk.denyWrites = true
        let blocked = await inbox.sendVoice(captured, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!blocked && driver.calls == 0)
        disk.denyWrites = false
        let sent = await inbox.sendVoice(captured, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(sent && driver.calls == 1)

        let canonical = ChatMessage(id: "83", threadID: "peer", body: "语音", outgoing: true,
                                    timestamp: 1_700_000_005, attachedVoice: voice)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [canonical], deferred: [], recalls: [incoming.key])
        }
        precondition(inbox.history("peer").filter(\.isLocal).isEmpty)
        precondition(inbox.voice(for: incoming.key) == nil)
        driver.failReceipt = true
        let interrupted = await inbox.sendVoice(captured, to: "peer", confirmedRecipient: "peer", using: driver)
        precondition(!interrupted && driver.calls == 2)
        disk.denyWrites = false
        let reopened = DemoStore(liveAccount: "voice_fixture", disk: disk)
        let row = reopened.history("peer").first { $0.isLocal }!
        precondition(reopened.displayPhase(row) == .needsReview)
        let replay = await reopened.submitText(row.key, confirmedRecipient: "peer", using: FixtureTextDriver())
        precondition(!replay)
        let offline = await demo.sendVoice(captured, to: "demo_yu", confirmedRecipient: "demo_yu", using: FixtureTextDriver())
        precondition(offline && demo.history("demo_yu").contains { demo.displayPhase($0) == .simulated })
        print("Voice checks passed: PCM capture format, decoded playback format, scope, recall, outbox and no replay.")
    }

    private static func checksAudioImport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xiaomei-voice-import-check-" + UUID().uuidString,
                                                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        func makeSound(_ name: String, sampleRate: Double, channels: UInt32, seconds: Double, compressed: Bool = false) throws -> URL {
            let url = folder.appendingPathComponent(name)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: channels, interleaved: false)!
            let settings: [String: Any] = compressed
                ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                   AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 128_000]
                : format.settings
            let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                         interleaved: false)
            let frames = Int(sampleRate * seconds)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            let samples = buffer.floatChannelData!
            var offset = 0
            while offset < frames {
                let length = min(4096, frames - offset)
                buffer.frameLength = UInt32(length)
                for index in 0..<length {
                    samples[0][index] = channels == 1 ? 0.1 : 0
                    if channels == 2 { samples[1][index] = Float(sin(Double(index + offset) * 2 * .pi * 420 / sampleRate)) * 0.5 }
                }
                try output.write(from: buffer)
                offset += length
            }
            return url
        }

        let wav = try makeSound("立体声.wav", sampleRate: 48_000, channels: 2, seconds: 1.25)
        let before = try Data(contentsOf: wav)
        let imported = try await ImportedVoice.read(wav)
        precondition(imported.name == "立体声.wav" && abs(Int(imported.recording.durationMS) - 1250) <= 2)
        precondition(VoiceWave.accepts(imported.recording.wav))
        let peak = imported.recording.pcm.withUnsafeBytes { bytes in
            let samples = bytes.bindMemory(to: Int16.self)
            return samples.lazy.map { abs(Int($0)) }.max() ?? 0
        }
        precondition(peak > 1000, "the non-silent right channel must survive downmixing")
        let after = try Data(contentsOf: wav)
        precondition(before == after)

        let m4a = try makeSound("录音.m4a", sampleRate: 44_100, channels: 2, seconds: 1.25, compressed: true)
        let compressed = try await ImportedVoice.read(m4a)
        precondition(abs(Int(compressed.recording.durationMS) - 1250) <= 50)
        let long = try makeSound("长语音.wav", sampleRate: 8_000, channels: 1, seconds: 61)
        let recording = try await ImportedVoice.read(long).recording
        let notes = try recording.notes()
        precondition(notes.count == 2 && notes.allSatisfy { $0.durationMS == 30_500 })
        let limit = try makeSound("超时.wav", sampleRate: 8_000, channels: 1, seconds: 301)
        do { _ = try await ImportedVoice.read(limit); preconditionFailure("overlong audio must not be trimmed silently") }
        catch VoiceImportIssue.tooLong {}

        let silk = folder.appendingPathComponent("语音.silk")
        var silence = Data([2])
        silence.append(contentsOf: "#!SILK_V3".utf8)
        silence.append(contentsOf: repeatElement(UInt8(0), count: 80)) // 40 comfort-noise packets
        try silence.write(to: silk)
        let decoded = try await ImportedVoice.read(silk)
        precondition(decoded.recording.durationMS == 800)
        try silence.prefix(10).write(to: silk)
        do { _ = try await ImportedVoice.read(silk); preconditionFailure("truncated SILK accepted") }
        catch VoiceImportIssue.unsupported {}

        let link = folder.appendingPathComponent("link.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: wav)
        do { _ = try await ImportedVoice.read(link); preconditionFailure("a symlink bypassed staging") }
        catch FileChoiceError.notRegular {}
        let oversized = folder.appendingPathComponent("oversized.wav")
        try Data([0]).write(to: oversized)
        let writer = try FileHandle(forWritingTo: oversized)
        try writer.truncate(atOffset: ImportedVoice.maxSourceBytes + 1)
        try writer.close()
        do { _ = try await ImportedVoice.read(oversized); preconditionFailure("oversized file accepted") }
        catch VoiceImportIssue.fileTooLarge {}
        let cancelled = Task { try await ImportedVoice.read(wav) }
        cancelled.cancel()
        do { _ = try await cancelled.value; preconditionFailure("cancelled import returned a draft") }
        catch is CancellationError {}
        print("Audio import checks passed: stereo resampling, AAC and SILK, 61-second split, duration and size bounds, source unchanged, and cancellation.")
    }

    private static func checksLongVoice() async throws {
        let limit = OutgoingVoice.maxSamples
        let one = try VoiceRecording(pcm: Data(repeating: 7, count: limit * 2))
        precondition(one.partCount == 1)
        let justOver = try VoiceRecording(pcm: Data(repeating: 7, count: (limit + 1) * 2))
        let balanced = try justOver.notes()
        precondition(balanced.count == 2 && abs(balanced[0].pcm.count - balanced[1].pcm.count) == 2)
        let recording = try VoiceRecording(pcm: Data(repeating: 7, count: (limit * 2 + 1) * 2))
        let notes = try recording.notes()
        precondition(notes.count == 3 && notes.reduce(into: Data()) { $0.append($1.pcm) } == recording.pcm)
        precondition(notes.allSatisfy { $0.durationMS <= 60_000 })
        let player = try AVAudioPlayer(data: recording.wav, fileTypeHint: AVFileType.wav.rawValue)
        precondition(VoiceWave.accepts(recording.wav) && player.duration > 120)
        precondition((try? VoiceRecording(pcm: Data(count: 2 * (VoiceRecording.maxSamples + 1)))) == nil)

        func fixture() async -> (DemoStore, VoiceDisk) {
            let disk = VoiceDisk()
            let store = DemoStore(liveAccount: "voice_fixture", disk: disk)
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [1], hasMore: false, messages: [
                    .init(id: "81", threadID: "peer", body: "fixture", outgoing: false, timestamp: 1_700_000_000)
                ], deferred: [])
            }
            return (store, disk)
        }
        let (done, doneDisk) = await fixture()
        let accepting = BatchDriver(disk: doneDisk, inbox: done)
        let wrong = await done.sendVoiceRecording(recording, to: "peer", confirmedRecipient: "other", using: accepting)
        precondition(wrong == .notStarted && accepting.calls.isEmpty)
        doneDisk.denyWrites = true
        let noWrite = await done.sendVoiceRecording(recording, to: "peer", confirmedRecipient: "peer", using: accepting)
        precondition(noWrite == .notStarted && accepting.calls.isEmpty)
        doneDisk.denyWrites = false
        let complete = await done.sendVoiceRecording(recording, to: "peer", confirmedRecipient: "peer", using: accepting)
        precondition(complete == .complete(3) && accepting.calls.count == 3 && done.voiceSendProgress == nil)
        precondition(Set(accepting.calls.map(\.delivery.clientID)).count == 3)

        let (partial, partialDisk) = await fixture()
        let uncertain = BatchDriver(disk: partialDisk, inbox: partial, failingPart: 2)
        let stopped = await partial.sendVoiceRecording(recording, to: "peer", confirmedRecipient: "peer", using: uncertain)
        precondition(stopped == .stopped(confirmed: 1, total: 3, uncertain: true) && uncertain.calls.count == 2)
        let persisted = DemoStore(liveAccount: "voice_fixture", disk: partialDisk)
        let rows = persisted.history("peer").filter(\.isLocal)
        precondition(rows.compactMap { $0.attachedVoice?.localPart?.index } == [1, 2, 3])
        precondition(rows.map(persisted.displayPhase) == [.accepted, .needsReview, .notSubmitted])
        for row in rows {
            let replay = await persisted.submitText(row.key, confirmedRecipient: "peer", using: FixtureTextDriver())
            precondition(!replay)
        }
        print("Long voice checks passed: balanced splitting, 120-second WAV, exact recipient, durable admission, and stopping on uncertainty.")
    }

    private static func readSynthesizedCAF(_ pcm: Data) throws -> OutgoingVoice {
        let stage = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("temporary-voice-" + UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: stage) }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)!
        let frames = UInt32(pcm.count / 2)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer.int16ChannelData![0], count: pcm.count))
        do {
            let file = try AVAudioFile(forWriting: stage, settings: format.settings,
                                       commonFormat: .pcmFormatInt16, interleaved: false)
            try file.write(from: buffer)
        }
        let output = try OutgoingVoice.fromCapture(stage)
        precondition(output.pcm == pcm)
        return output
    }
}
