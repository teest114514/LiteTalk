import AVFoundation
import Foundation
import Observation
import Speech

enum VoiceTranscriptionLanguage: String, CaseIterable, Identifiable {
    case mandarin = "zh-CN", cantonese = "zh-HK", english = "en-US"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .mandarin: String(localized: "普通话")
        case .cantonese: String(localized: "粤语")
        case .english: "English"
        }
    }
}

enum VoiceTranscriptionIssue: Error {
    case unsupported, permission, audio, noText, recognition, timeout

    var message: String {
        switch self {
        case .unsupported: String(localized: "这台设备目前无法离线识别所选语言。可更换语言；不会改用云端。")
        case .permission: String(localized: "未授权语音识别。可在系统设置里允许后重试。")
        case .audio: String(localized: "暂时无法取得这条语音，或音频格式不受支持。")
        case .noText: String(localized: "没有识别到文字。可检查语音所用的语言。")
        case .recognition: String(localized: "本机识别未完成，可重试或更换语言。")
        case .timeout: String(localized: "本机识别超时，可重试。")
        }
    }
}

@MainActor
struct VoiceRecognitionDriver {
    var supportsLocalRecognition: () -> Bool
    var authorize: () async -> Bool
    var recognize: (Data) async throws -> String

    static func system(_ language: VoiceTranscriptionLanguage) -> Self {
        let locale = Locale(identifier: language.rawValue)
        return .init(supportsLocalRecognition: {
            SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition == true
        }, authorize: {
            let status = SFSpeechRecognizer.authorizationStatus()
            if status != .notDetermined { return status == .authorized }
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        }, recognize: { pcm in
            guard let recognizer = SFSpeechRecognizer(locale: locale),
                  recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
                throw VoiceTranscriptionIssue.unsupported
            }
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw VoiceTranscriptionIssue.permission }
            try Task.checkCancellation()
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(OutgoingVoice.sampleRate),
                                             channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(pcm.count / 2)),
                  let samples = buffer.int16ChannelData?[0] else { throw VoiceTranscriptionIssue.audio }
            buffer.frameLength = buffer.frameCapacity
            _ = pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = false
            request.taskHint = .dictation
            let (events, continuation) = AsyncThrowingStream<String, Error>.makeStream()
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    continuation.yield(result.bestTranscription.formattedString)
                    continuation.finish()
                } else if error != nil {
                    continuation.finish(throwing: VoiceTranscriptionIssue.recognition)
                }
            }
            defer {
                task.cancel()
                withExtendedLifetime(recognizer) {}
            }
            request.append(buffer)
            request.endAudio()
            for try await answer in events {
                try Task.checkCancellation()
                return answer
            }
            try Task.checkCancellation()
            throw VoiceTranscriptionIssue.recognition
        })
    }
}

@MainActor
@Observable
final class VoiceTranscription {
    enum Phase: Equatable {
        case idle, authorizing, loading, recognizing(Int, Int), result(String), failed(String)

        var busy: Bool {
            switch self {
            case .authorizing, .loading, .recognizing: true
            default: false
            }
        }
    }

    private(set) var phase: Phase = .idle
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    private static let maxCharacters = 8_000
    private static let maxSegmentFrames = Int(OutgoingVoice.sampleRate) * 55

    func start(driver: VoiceRecognitionDriver, permits: @escaping () -> Bool,
               load: @escaping () async throws -> Data) {
        guard !phase.busy, permits() else { return }
        guard driver.supportsLocalRecognition() else {
            phase = .failed(VoiceTranscriptionIssue.unsupported.message)
            return
        }
        let id = UUID()
        generation = id
        phase = .authorizing
        worker = Task {
            defer {
                if generation == id {
                    worker = nil
                    timeout?.cancel()
                    timeout = nil
                    if phase.busy { phase = .idle }
                }
            }
            @MainActor func current() -> Bool { !Task.isCancelled && generation == id && permits() }
            do {
                guard current() else { return }
                let allowed = await driver.authorize()
                guard current() else { return }
                guard allowed else { throw VoiceTranscriptionIssue.permission }
                phase = .loading
                scheduleTimeout(id, permits: permits)
                let wav: Data
                do { wav = try await load() } catch { throw VoiceTranscriptionIssue.audio }
                guard current() else { return }
                guard VoiceWave.accepts(wav) else { throw VoiceTranscriptionIssue.audio }
                let parts = Self.segments(wav)
                var lines: [String] = []
                var count = 0
                for (index, span) in parts.enumerated() {
                    guard current() else { return }
                    phase = .recognizing(index + 1, parts.count)
                    let text = try await driver.recognize(wav.subdata(in: span))
                    guard current() else { return }
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        count += clean.count + (lines.isEmpty ? 0 : 1)
                        guard count <= Self.maxCharacters else { throw VoiceTranscriptionIssue.recognition }
                        lines.append(clean)
                    }
                }
                guard !lines.isEmpty else { throw VoiceTranscriptionIssue.noText }
                phase = .result(lines.joined(separator: "\n"))
            } catch {
                guard current() else { return }
                phase = .failed((error as? VoiceTranscriptionIssue ?? .recognition).message)
            }
        }
    }

    func clear() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        timeout?.cancel()
        timeout = nil
        phase = .idle
    }

    private func scheduleTimeout(_ id: UUID, permits: @escaping () -> Bool) {
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            guard let self, generation == id, phase.busy else { return }
            let visible = permits()
            clear()
            if visible { phase = .failed(VoiceTranscriptionIssue.timeout.message) }
        }
    }

    // Balanced chunks avoid sending a subsecond tail to a separate recognition
    // task. Every complete PCM frame belongs to exactly one segment.
    private static func segments(_ wav: Data) -> [Range<Data.Index>] {
        let frames = (wav.count - 44) / 2
        let parts = (frames + maxSegmentFrames - 1) / maxSegmentFrames
        let span = ((frames + parts - 1) / parts) * 2
        let first = wav.startIndex + 44
        return stride(from: first, to: wav.endIndex, by: span).map { $0..<min($0 + span, wav.endIndex) }
    }
}
