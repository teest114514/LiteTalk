import Foundation

@main
@MainActor
private enum VoiceTranscriptionChecks {
    private static func until(_ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), .now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(predicate())
    }

    static func main() async {
        let panel = VoiceTranscription()
        var loads = 0
        var permissions = 0
        let single = VoiceWave.wrap(Data(repeating: 7, count: 8_000))
        var driver = VoiceRecognitionDriver(supportsLocalRecognition: { false }, authorize: {
            permissions += 1
            return true
        }, recognize: { _ in preconditionFailure("Unsupported locale cannot start recognition") })
        panel.start(driver: driver, permits: { true }) { loads += 1; return single }
        precondition(panel.phase == .failed(VoiceTranscriptionIssue.unsupported.message))
        precondition(loads == 0 && permissions == 0)

        driver.supportsLocalRecognition = { true }
        driver.authorize = { permissions += 1; return false }
        panel.start(driver: driver, permits: { true }) { loads += 1; return single }
        await until { panel.phase == .failed(VoiceTranscriptionIssue.permission.message) }
        precondition(loads == 0 && permissions == 1)

        driver.authorize = { true }
        panel.start(driver: driver, permits: { true }) { Data(repeating: 0, count: 64) }
        await until { panel.phase == .failed(VoiceTranscriptionIssue.audio.message) }

        let bytes = Int(OutgoingVoice.sampleRate) * 2 * 300
        var pcm = Data(repeating: 1, count: bytes)
        for i in 0..<6 { pcm[i * (bytes / 6)] = UInt8(10 + i) }
        let long = VoiceWave.wrap(pcm)
        var recognized = Data()
        var segments = 0
        driver.recognize = { part in
            precondition(part.count.isMultiple(of: 2) && part.count <= 55 * Int(OutgoingVoice.sampleRate) * 2)
            precondition(part.first == UInt8(10 + segments))
            recognized.append(part)
            segments += 1
            return " part \(segments) "
        }
        panel.start(driver: driver, permits: { true }) { long }
        await until { if case .result = panel.phase { true } else { false } }
        precondition(segments == 6 && recognized == pcm)
        precondition(panel.phase == .result((1...6).map { "part \($0)" }.joined(separator: "\n")))

        var late: CheckedContinuation<String, Error>?
        var accessible = true
        driver.recognize = { _ in try await withCheckedThrowingContinuation { late = $0 } }
        panel.start(driver: driver, permits: { accessible }) { single }
        await until { late != nil }
        accessible = false // Simulate recall or account/attachment no longer available.
        late?.resume(returning: "not visible")
        late = nil
        await until { panel.phase == .idle }

        accessible = true
        panel.start(driver: driver, permits: { accessible }) { single }
        await until { late != nil }
        panel.clear() // Dismiss or background while Speech still has a pending callback.
        driver.recognize = { _ in "current" }
        panel.start(driver: driver, permits: { true }) { single }
        late?.resume(returning: "old generation")
        late = nil
        await until { panel.phase == .result("current") }
        panel.clear()
        precondition(panel.phase == .idle)
        print("VoiceTranscriptionChecks: offline admission, permission, bounded PCM segments and stale-result suppression passed")
    }
}
