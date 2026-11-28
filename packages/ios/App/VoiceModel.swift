import AVFoundation
import Foundation
import Observation

struct VoicePart: Codable, Equatable, Sendable {
    let sequence: UUID
    let index: Int
    let count: Int

    var isValid: Bool { (2...VoiceRecording.maxParts).contains(count) && (1...count).contains(index) }
    var label: String { "第 \(index)/\(count) 段" }
}

struct AttachedVoice: Codable, Equatable {
    let durationMS: UInt32?
    let protectedPacket: Data?
    var localPart: VoicePart? = nil
    enum StreamState: String, Codable { case pending, incomplete, cancelled }
    var streamState: StreamState? = nil
    var settleAt: TimeInterval? = nil
    var unreadOnSettlement: Bool? = nil

    var isHiddenStream: Bool { streamState == .pending || streamState == .cancelled }

    var isValid: Bool {
        guard let streamState else {
            return settleAt == nil && unreadOnSettlement == nil && validPlayback
        }
        guard localPart == nil, protectedPacket == nil, durationMS == nil else { return false }
        if streamState == .pending {
            return settleAt.map { $0.isFinite && $0 > 0 } ?? (unreadOnSettlement == nil)
        }
        return settleAt == nil && unreadOnSettlement == nil
    }

    private var validPlayback: Bool {
        (durationMS.map { (1...300_000).contains($0) } ?? true) &&
            (protectedPacket.map { !$0.isEmpty && $0.count <= 24 * 1024 } ?? true) &&
            (localPart.map { $0.isValid && protectedPacket == nil &&
                (durationMS.map { (200...60_000).contains($0) } ?? false) } ?? true)
    }

    var lengthLabel: String? { durationMS.map { VoiceWave.duration(Double($0) / 1000) } }
}

enum VoiceIssue: Error { case denied, unsupported, recording, tooShort, interrupted }

struct OutgoingVoice: Sendable {
    static let sampleRate: UInt32 = 16_000
    static let maxSamples = 960_000
    static let minSamples = 3200
    let pcm: Data

    init(pcm: Data) throws {
        guard pcm.count.isMultiple(of: 2), pcm.count <= Self.maxSamples * 2 else { throw VoiceIssue.unsupported }
        guard pcm.count >= Self.minSamples * 2 else { throw VoiceIssue.tooShort }
        self.pcm = pcm
    }

    var durationMS: UInt32 { UInt32(pcm.count / 2) * 1000 / Self.sampleRate }
    var wav: Data { VoiceWave.wrap(pcm) }

    /// Read the canonical mono PCM capture, not arbitrary sound files. The
    /// recorder's duration is capped by the hardware recording API as well.
    static func fromCapture(_ url: URL) throws -> OutgoingVoice {
        try .init(pcm: readCapture(url, limit: maxSamples))
    }

    fileprivate static func readCapture(_ url: URL, limit: Int) throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.sampleRate == Double(sampleRate),
              file.processingFormat.channelCount == 1,
              (1...Int64(limit + 1024)).contains(file.length),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(min(file.length, Int64(limit))))
        else { throw VoiceIssue.unsupported }
        try file.read(into: buffer)
        guard let channel = buffer.int16ChannelData?[0] else { throw VoiceIssue.unsupported }
        // Apple platforms ship little-endian hardware; this matches SILK PCM input.
        return Data(bytes: channel, count: Int(buffer.frameLength) * 2)
    }
}

/// One reviewed capture. Each transport submission is independently bounded
/// to the existing single-note SILK limit.
struct VoiceRecording: Sendable {
    static let maxParts = 5
    static let maxSamples = OutgoingVoice.maxSamples * maxParts
    static let maxSeconds = Double(maxSamples) / Double(OutgoingVoice.sampleRate)
    let pcm: Data

    init(pcm: Data) throws {
        guard pcm.count.isMultiple(of: 2), pcm.count <= Self.maxSamples * 2 else { throw VoiceIssue.unsupported }
        guard pcm.count >= OutgoingVoice.minSamples * 2 else { throw VoiceIssue.tooShort }
        self.pcm = pcm
    }

    static func fromCapture(_ url: URL) throws -> Self {
        try .init(pcm: OutgoingVoice.readCapture(url, limit: maxSamples))
    }

    var durationMS: UInt32 { UInt32(UInt64(pcm.count / 2) * 1000 / UInt64(OutgoingVoice.sampleRate)) }
    var partCount: Int { (pcm.count / 2 + OutgoingVoice.maxSamples - 1) / OutgoingVoice.maxSamples }
    var wav: Data { VoiceWave.wrap(pcm) }

    func notes() throws -> [OutgoingVoice] {
        // Same balanced split as upstream: no tiny tail when a capture barely
        // exceeds one minute. Every byte belongs to exactly one note.
        let samples = pcm.count / 2
        let span = ((samples + partCount - 1) / partCount) * 2
        return try stride(from: 0, to: pcm.count, by: span).map { offset in
            let start = pcm.index(pcm.startIndex, offsetBy: offset)
            let end = pcm.index(pcm.startIndex, offsetBy: min(offset + span, pcm.count))
            return try OutgoingVoice(pcm: pcm.subdata(in: start..<end))
        }
    }
}

enum VoiceImportIssue: Error { case fileTooLarge, tooLong, unsupported }

struct ImportedVoice: Sendable {
    static let maxSourceBytes: UInt64 = 25 * 1024 * 1024 - 17
    private static let maxSILKBytes: UInt64 = 4 * 1024 * 1024
    let name: String
    let recording: VoiceRecording

    static func read(_ selected: URL) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) { try decode(selected) }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func decode(_ selected: URL) throws -> Self {
        try Task.checkCancellation()
        guard selected.isFileURL else { throw VoiceImportIssue.unsupported }
        let staged: DiskOutgoingFile
        do {
            staged = try DiskOutgoingFile.stage(selected, name: stagingName(selected.pathExtension),
                                                minimum: 1, maximum: maxSourceBytes)
        } catch FileChoiceError.tooLarge {
            throw VoiceImportIssue.fileTooLarge
        }
        let leaf = selected.lastPathComponent
        return try decodeStaged(staged, name: AttachedFile.validName(leaf) ? leaf : "导入的音频")
    }

    static func stagingName(_ fileSuffix: String) -> String {
        let suffix = fileSuffix.lowercased()
        let safe = (1...8).contains(suffix.utf8.count) &&
            suffix.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
        return safe ? "audio." + suffix : "audio"
    }

    fileprivate static func decodeStaged(_ staged: DiskOutgoingFile, name: String) throws -> Self {
        guard staged.staging.ready, staged.staging.expectedBytes <= maxSourceBytes else { throw VoiceImportIssue.unsupported }
        defer { withExtendedLifetime(staged) {} }
        let url = staged.staging.url
        let handle = try FileHandle(forReadingFrom: url)
        let prefix = try handle.read(upToCount: 10) ?? Data()
        try handle.close()
        let magic = Array("#!SILK_V3".utf8)
        let isSILK = prefix.starts(with: magic) || prefix.dropFirst().starts(with: magic)
        let recording: VoiceRecording
        if isSILK {
            guard staged.staging.expectedBytes <= maxSILKBytes else { throw VoiceImportIssue.fileTooLarge }
            let source = try Data(contentsOf: url)
            let reply = source.withUnsafeBytes { bytes in
                let input = bytes.bindMemory(to: UInt8.self)
                return xm_decode_imported_silk(input.baseAddress, input.count)
            }
            defer { xm_session_reply_free(reply) }
            try Task.checkCancellation()
            guard let bytes = reply.bytes, (45...VoiceWave.maxBytes).contains(reply.len)
            else { throw VoiceImportIssue.unsupported }
            let wav = Data(bytes: bytes, count: reply.len)
            guard VoiceWave.accepts(wav) else { throw VoiceImportIssue.unsupported }
            recording = try VoiceRecording(pcm: Data(wav.dropFirst(44)))
        } else {
            recording = try transcode(url)
        }
        try Task.checkCancellation()
        return .init(name: name, recording: recording)
    }

    /// Read only the staged local file. The converter consumes small PCM
    /// buffers and never allocates storage based on compressed file metadata.
    private static func transcode(_ url: URL) throws -> VoiceRecording {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let original = file.processingFormat
        let rate = original.sampleRate
        let capacity: AVAudioFrameCount = 8192
        guard rate.isFinite, (8_000...192_000).contains(rate),
              (1...8).contains(original.channelCount),
              let native = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                        sampleRate: Double(OutgoingVoice.sampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: original, to: native),
              let from = AVAudioPCMBuffer(pcmFormat: original, frameCapacity: capacity),
              let to = AVAudioPCMBuffer(pcmFormat: native, frameCapacity: capacity)
        else { throw VoiceImportIssue.unsupported }
        converter.downmix = true
        let sourceFrames = file.length
        guard sourceFrames > 0 else { throw VoiceImportIssue.unsupported }
        guard Double(sourceFrames) <= rate * VoiceRecording.maxSeconds else { throw VoiceImportIssue.tooLong }
        var pcm = Data()
        var readFrames: AVAudioFramePosition = 0
        var errorFromInput: Error?
        // Enough iterations even for a converter that emits only a small
        // fraction of each requested output block.
        let maxPasses = (VoiceRecording.maxSamples / Int(capacity) + 4) * 8
        for _ in 0..<maxPasses {
            try Task.checkCancellation()
            let before = readFrames
            to.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: to, error: &conversionError) { count, state in
                let remaining = sourceFrames - readFrames
                guard remaining > 0, errorFromInput == nil else {
                    state.pointee = .endOfStream
                    return nil
                }
                do {
                    try Task.checkCancellation()
                    from.frameLength = 0
                    let request = min(AVAudioFrameCount(min(remaining, Int64(capacity))), count)
                    guard request > 0 else { throw VoiceImportIssue.unsupported }
                    try file.read(into: from, frameCount: request)
                    guard from.frameLength > 0, from.frameLength <= request else { throw VoiceImportIssue.unsupported }
                    readFrames += AVAudioFramePosition(from.frameLength)
                    state.pointee = .haveData
                    return from
                } catch {
                    errorFromInput = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let errorFromInput { throw errorFromInput }
            if conversionError != nil || status == .error { throw VoiceImportIssue.unsupported }
            if to.frameLength > 0 {
                let bytes = Int(to.frameLength) * 2
                guard pcm.count + bytes <= VoiceRecording.maxSamples * 2 else { throw VoiceImportIssue.tooLong }
                guard let samples = to.int16ChannelData?[0] else { throw VoiceImportIssue.unsupported }
                pcm.append(UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self), count: bytes)
            }
            if status == .endOfStream {
                guard readFrames == sourceFrames else { throw VoiceImportIssue.unsupported }
                return try VoiceRecording(pcm: pcm)
            }
            if readFrames == before && to.frameLength == 0 { throw VoiceImportIssue.unsupported }
        }
        throw VoiceImportIssue.unsupported
    }
}

struct MCPPreparedVoice: Sendable {
    let identity: MCPFileIdentity
    let recording: VoiceRecording
    let noteDigests: [String]

    private init(identity: MCPFileIdentity, recording: VoiceRecording, noteDigests: [String]) {
        self.identity = identity
        self.recording = recording
        self.noteDigests = noteDigests
    }

    static func fingerprint(_ identity: MCPFileIdentity) -> String {
        MCPFileIdentity.digest(Data(("xiaomei.mcp-voice.v1\u{0}" + identity.fingerprint).utf8))
    }

    static func prepare(_ file: OutgoingFile, identity: MCPFileIdentity) throws -> Self {
        try Task.checkCancellation()
        guard identity.matches(file) else { throw VoiceImportIssue.unsupported }
        let name = ImportedVoice.stagingName((file.name as NSString).pathExtension)
        let staging = try AttachmentStaging(name: name, boundary: .exact(UInt64(identity.count)), readable: true)
        try staging.writeVerifiedPayload(file.bytes, maximum: MCPFileIdentity.maximumBytes)
        let imported = try ImportedVoice.decodeStaged(.init(staging: staging, sha256: identity.sha256), name: file.name)
        let notes = try imported.recording.notes()
        try Task.checkCancellation()
        return .init(identity: identity, recording: imported.recording,
                     noteDigests: notes.map { MCPFileIdentity.digest($0.pcm) })
    }
}

struct MCPVoicePart: Codable, Equatable {
    let batch: UUID
    let fingerprint: String
    let index: Int
    let total: Int

    var isValid: Bool {
        AttachedFile.validDigest(fingerprint) && (1...VoiceRecording.maxParts).contains(total) && (1...total).contains(index)
    }

    var displayedPart: VoicePart? {
        total > 1 ? .init(sequence: batch, index: index, count: total) : nil
    }
}

struct ManualVoicePart: Codable, Equatable {
    let batch: UUID
    let recordingDigest: String
    let noteDigest: String
    let index: Int
    let total: Int

    var isValid: Bool {
        AttachedFile.validDigest(recordingDigest) && AttachedFile.validDigest(noteDigest) &&
            (1...VoiceRecording.maxParts).contains(total) && (1...total).contains(index)
    }
    var displayedPart: VoicePart? {
        total > 1 ? .init(sequence: batch, index: index, count: total) : nil
    }
}

struct VoiceRetryAudio: Sendable {
    let recordingDigest: String
    let noteDigests: [String]
    let notes: [OutgoingVoice]

    init(_ recording: VoiceRecording, notes: [OutgoingVoice]) {
        recordingDigest = MCPFileIdentity.digest(recording.pcm)
        noteDigests = notes.map { MCPFileIdentity.digest($0.pcm) }
        self.notes = notes
    }

    static func read(_ url: URL) async throws -> Self {
        let imported = try await ImportedVoice.read(url)
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try Self(imported.recording, notes: imported.recording.notes())
        }
        let prepared = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        return prepared
    }
}

struct FailedVoiceRetry: Equatable {
    struct Entry: Equatable {
        let key: MessageKey
        let delivery: TextDelivery
        let part: ManualVoicePart
        let duration: UInt32
    }
    let batch: UUID
    let recipient: String
    let account: String
    let parts: [Entry]
    let confirmed: Int

    var remaining: Int { parts.count - confirmed }

    func matches(_ audio: VoiceRetryAudio) -> Bool {
        audio.recordingDigest == parts.first?.part.recordingDigest &&
            audio.notes.count == parts.count && audio.noteDigests == parts.map(\.part.noteDigest) &&
            audio.notes.map(\.durationMS) == parts.map(\.duration)
    }
}

struct VoiceSendProgress: Equatable {
    let recipient: String
    var confirmed: Int
    let total: Int
}

enum VoiceRecordingResult: Equatable {
    case complete(Int)
    case notStarted
    case stopped(confirmed: Int, total: Int, uncertain: Bool)
}

enum VoiceWave {
    static let maxBytes = 44 + VoiceRecording.maxSamples * 2
    static let maxEncodedBytes = 4 * 1024 * 1024

    /// The bridge validates and decodes the stream before returning its
    /// untouched original. This check also rejects a mismatched WAV reply.
    static func acceptsEncoded(_ bytes: Data) -> Bool {
        let marker = Data("#!SILK_V3".utf8)
        return (11...maxEncodedBytes).contains(bytes.count) &&
            (bytes.starts(with: marker) || bytes.dropFirst().starts(with: marker))
    }

    static func wrap(_ pcm: Data) -> Data {
        var wave = Data()
        func put16(_ number: UInt16) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        func put32(_ number: UInt32) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        wave.append(contentsOf: "RIFF".utf8); put32(UInt32(36 + pcm.count))
        wave.append(contentsOf: "WAVEfmt ".utf8); put32(16); put16(1); put16(1)
        put32(16_000); put32(32_000); put16(2); put16(16)
        wave.append(contentsOf: "data".utf8); put32(UInt32(pcm.count))
        wave.append(pcm)
        return wave
    }

    /// Accept only canonical 16 kHz mono PCM returned by the upstream decoder.
    static func accepts(_ wav: Data) -> Bool {
        guard wav.count > 44, wav.count <= maxBytes, wav.count.isMultiple(of: 2) else { return false }
        let h = Array(wav.prefix(44))
        func u32(_ index: Int) -> UInt32 {
            UInt32(h[index]) | UInt32(h[index + 1]) << 8 |
                UInt32(h[index + 2]) << 16 | UInt32(h[index + 3]) << 24
        }
        return h[0..<4].elementsEqual("RIFF".utf8) && u32(4) == wav.count - 8 &&
            h[8..<16].elementsEqual("WAVEfmt ".utf8) && u32(16) == 16 &&
            Array(h[20..<24]) == [1, 0, 1, 0] && u32(24) == 16_000 && u32(28) == 32_000 &&
            Array(h[32..<36]) == [2, 0, 16, 0] && h[36..<40].elementsEqual("data".utf8) &&
            u32(40) == wav.count - 44
    }

    static func duration(_ seconds: Double) -> String {
        let time = Int(max(0, seconds.rounded(.up)))
        return "\(time / 60):" + String(format: "%02d", time % 60)
    }
}

enum VoiceExportFormat: String, CaseIterable, Identifiable {
    case wav, silk
    var id: Self { self }
    var title: String { self == .silk ? "SILK 原件" : "WAV 副本" }
    var encoded: Bool { self == .silk }

    /// The guarded bridge verifies native media bytes before this format
    /// check. Never save a WAV under a SILK name or silently fall back.
    func stageNativeBytes(_ data: Data) async throws -> VerifiedStagedCopy {
        guard encoded ? VoiceWave.acceptsEncoded(data) : VoiceWave.accepts(data) else { throw VoiceIssue.unsupported }
        return try await .stage(data, name: "语音." + rawValue,
                                maximum: encoded ? VoiceWave.maxEncodedBytes : VoiceWave.maxBytes)
    }
}

struct VoiceExportSource: Equatable {
    let key: MessageKey
    let account: String
    let voice: AttachedVoice

    init?(key: MessageKey, store: DemoStore) {
        guard store.hasOpenLiveInbox,
              let voice = store.localReadMessage(key, thread: key.threadID)?.attachedVoice,
              voice.isValid, voice.protectedPacket != nil else { return nil }
        self.key = key
        self.account = store.snapshot.account
        self.voice = voice
    }

    func isCurrent(in store: DemoStore) -> Bool {
        Self(key: key, store: store) == self
    }
}

struct VoiceSubmission {
    let delivery: TextDelivery
    let voice: OutgoingVoice
    let confirmedRecipient: String
    var part: VoicePart? = nil
}

@MainActor
protocol VoiceSubmissionDriver {
    var account: String { get }
    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: VoiceSubmissionDriver {
    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        return .simulated
    }
}

#if os(iOS)
@MainActor
@Observable
final class VoiceCapture {
    private var recorder: AVAudioRecorder?
    private var directory: URL?
    private var approvedRequest = UUID()
    private(set) var requesting = false
    private(set) var recording = false
    private(set) var elapsed: Double = 0
    private(set) var level: Double = 0

    /// Request permission only after the user presses Record.
    func start() async throws {
        guard recorder == nil, !requesting else { throw VoiceIssue.recording }
        requesting = true
        let request = UUID()
        approvedRequest = request
        defer { if approvedRequest == request { requesting = false } }
        let allowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { allowed in continuation.resume(returning: allowed) }
        }
        guard approvedRequest == request, !Task.isCancelled else { throw VoiceIssue.interrupted }
        guard allowed else { throw VoiceIssue.denied }

        LocalMediaStorage.captureAbandoned()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xiaomei-voice-" + request.uuidString,
                                                                                    isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        directory = folder
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let recorder = try AVAudioRecorder(url: folder.appendingPathComponent("capture.caf"), settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false
            ])
            recorder.isMeteringEnabled = true
            guard recorder.prepareToRecord(), recorder.record(forDuration: VoiceRecording.maxSeconds)
            else { throw VoiceIssue.recording }
            self.recorder = recorder
            elapsed = 0
            level = 0
            recording = true
        } catch {
            discard()
            throw error
        }
    }

    /// False after the fixed limit or an interruption stopped the recorder.
    func tick() -> Bool {
        guard let recorder, recorder.isRecording else { return false }
        elapsed = min(VoiceRecording.maxSeconds, recorder.currentTime)
        recorder.updateMeters()
        level = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 55) / 55))
        return true
    }

    func finish() throws -> VoiceRecording {
        guard let recorder else { throw VoiceIssue.recording }
        recorder.stop()
        defer { discard() }
        return try VoiceRecording.fromCapture(recorder.url)
    }

    func discard() {
        approvedRequest = UUID()
        let active = recorder != nil || directory != nil
        recorder?.stop()
        recorder = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        requesting = false
        recording = false
        level = 0
        if active { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}

@MainActor
@Observable
final class VoicePlayer {
    private var player: AVAudioPlayer?
    private var active = false
    private(set) var playing = false
    private(set) var progress = 0.0
    private(set) var duration = 0.0
    var elapsed: Double { progress * duration }

    func start(_ wav: Data) throws {
        stop()
        guard VoiceWave.accepts(wav) else { throw VoiceIssue.unsupported }
        let player = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
        guard player.duration > 0, player.duration <= VoiceRecording.maxSeconds else { throw VoiceIssue.unsupported }
        duration = player.duration
        self.player = player
        do { try resume() } catch { stop(); throw error }
    }

    func resume() throws {
        guard let player else { throw VoiceIssue.unsupported }
        if progress >= 1 { seek(0) }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        active = true
        guard player.prepareToPlay(), player.play() else { releaseSession(); throw VoiceIssue.unsupported }
        playing = true
    }

    func pause() {
        guard playing, let player else { return }
        player.pause()
        progress = min(1, max(0, player.currentTime / max(duration, 0.001)))
        playing = false
        releaseSession()
    }

    func seek(_ fraction: Double) {
        guard let player, fraction.isFinite else { return }
        progress = min(1, max(0, fraction))
        player.currentTime = progress * duration
    }

    func tick() {
        guard let player else { return }
        if !player.isPlaying {
            progress = 1
            playing = false
            releaseSession()
            return
        }
        progress = min(1, max(0, player.currentTime / max(player.duration, 0.001)))
    }

    func stop() {
        player?.stop()
        player = nil
        playing = false
        progress = 0
        duration = 0
        releaseSession()
    }

    private func releaseSession() {
        if active { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        active = false
    }
}
#endif
