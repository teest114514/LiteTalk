import AVFoundation
import Foundation

@main
private enum CallAudioChecks {
    static func main() throws {
        try checkOfflineGraph()
        if !CommandLine.arguments.contains("--playback-only") {
            try checkPacketization()
        }
        print("Call audio checks passed (including isolated playback mute).")
    }

    private static func checkOfflineGraph() throws {
        let port = try CallAudioPort.preview()
        precondition(port.active && port.microphoneGeneration == 0 && !port.mute(false))
        let engine = AVAudioEngine()
        let format = try CallAudioGraph.format()
        let playback = try CallAudioGraph.installPlayback(port, on: engine)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 257)
        try engine.start()
        defer { engine.stop() }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 257)!
        var peak: Float = 0
        for index in 0..<16 {
            let status = try engine.renderOffline(index % 2 == 0 ? 257 : 211, to: buffer)
            precondition(status == .success, "source graph did not render")
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            peak = max(peak, samples.map { abs($0) }.max() ?? 0)
        }
        precondition((0.02..<0.25).contains(peak), "unexpected output level \(peak)")
        playback.setMuted(true)
        for index in 0..<8 {
            let status = try engine.renderOffline(257, to: buffer)
            precondition(status == .success && port.active && port.microphoneGeneration == 0)
            let rendered = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            if index > 2 { precondition(rendered.allSatisfy { abs($0) < 0.00001 }, "muted receive bus is audible") }
        }
        playback.setMuted(false)
        var resumed: Float = 0
        for _ in 0..<5 {
            let status = try engine.renderOffline(251, to: buffer)
            precondition(status == .success)
            let rendered = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            resumed = max(resumed, rendered.map { abs($0) }.max() ?? 0)
        }
        precondition(resumed > 0.02, "unmuting did not restore playback")
        port.stop()
        let status = try engine.renderOffline(173, to: buffer)
        precondition(status == .success)
        let silence = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        precondition(!silence.isEmpty && silence.allSatisfy { $0 == 0 })
    }

    private static func checkPacketization() throws {
        let stereo = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let quantum = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 480)!
        quantum.frameLength = 480
        let converter = try CallCaptureConverter(input: stereo)
        func fill(_ value: Float) {
            for channel in 0..<2 { quantum.floatChannelData![channel].update(repeating: value, count: 480) }
        }
        fill(0.25)
        converter.convert(quantum, generation: 1) { _ in preconditionFailure("less than one frame") }
        converter.convert(quantum, generation: 0) { _ in preconditionFailure("captured while muted") }
        fill(-0.25)
        let reference = try CallCaptureConverter(input: stereo)
        var frames: [[Int16]] = []
        var cleanFrames: [[Int16]] = []
        for _ in 0..<8 {
            converter.convert(quantum, generation: 2) { samples in
                let slice = UnsafeBufferPointer(start: samples, count: CallAudioPort.frameSamples)
                frames.append(Array(slice))
            }
            reference.convert(quantum, generation: 2) { samples in
                cleanFrames.append(Array(UnsafeBufferPointer(start: samples, count: CallAudioPort.frameSamples)))
            }
        }
        precondition((3...4).contains(frames.count), "480 input frames at 48kHz should yield about 160 output samples each")
        precondition(frames == cleanFrames, "retired PCM joined a new frame")
        precondition(frames.allSatisfy { $0.contains { $0 < -1024 } }, "resampler produced no signal")
    }
}
