import CoreMedia
import Foundation
import VideoToolbox

private final class Decoded {
    var width = 0
    var height = 0
    var error: OSStatus = 0
}

@main
private enum CallVideoChecks {
    static func main() throws {
        checkDiagnostics()
        if CommandLine.arguments.dropFirst().elementsEqual(["--diagnostics-only"]) { return }
        precondition(CommandLine.arguments.count == 3)
        let equal = try CallVideoSamples.units(Data([0, 0, 0, 1, 0x67, 0x80, 0, 0, 1, 0x65, 0x80]))
        precondition(equal == [4..<6, 9..<11])
        for bytes in [Data(), Data([1, 0, 0, 1, 0x65]), Data([0, 0, 1, 0, 0, 1, 0x65])] {
            do { _ = try CallVideoSamples.units(bytes); preconditionFailure("invalid Annex-B admitted") }
            catch CallVideoError.invalidUnit {}
        }
        try check(.h264, at: CommandLine.arguments[1], sliceTag: 5)
        try check(.hevc, at: CommandLine.arguments[2], sliceTag: nil)
        print("Call video checks passed: H.264 and HEVC both decoded, strict framing and reset fences.")
    }

    static func checkDiagnostics() {
        let outbound = CallVideoDiagnostic.Uplink(codec: .hevc, captured: 10, encoded: 7, queued: 5,
                                                  totalPackets: 98, baseline: 90)
        var inbound = CallVideoDiagnostic.Downlink()
        inbound.record(submitted: true)
        inbound.record(submitted: false)
        inbound.record(submitted: true)
        let report = CallVideoDiagnostic(camera: .on, uplink: outbound, downlink: inbound,
                                         downlinkIsSelectedGroupStream: true).report(build: "77")
        precondition(report == """
        XiaoeMei call video diagnostic v1
        build=77
        camera=on
        uplink.codec=hevc captured=10 encoded=7 queued=5 udp_packets=8
        downlink.stream=selected_group renderer_submitted=2 renderer_rejected=1
        """)
        let inactive = CallVideoDiagnostic(camera: .off, uplink: nil, downlink: nil,
                                           downlinkIsSelectedGroupStream: false).report(build: "3\nprivate-content")
        precondition(inactive == """
        XiaoeMei call video diagnostic v1
        build=unknown
        camera=off
        uplink=unavailable
        downlink.stream=direct status=unavailable
        """)
        let newCounter = CallVideoDiagnostic.Uplink(codec: .h264, captured: 0, encoded: 0, queued: 0,
                                                    totalPackets: 0, baseline: UInt64.max)
        precondition(newCounter.packets == 0)
        print("Call video diagnostics checks passed: send counter baseline, receive outcomes, unavailable state and redacted report format.")
    }

    static func check(_ codec: CallVideoFrame.Codec, at path: String, sliceTag: UInt8?) throws {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        var bridge = CallVideoSamples()
        let sample = try bridge.sample(.init(bytes: bytes, codec: codec, timestamp: 25, orientation: 1, flags: 7))
        let format = CMSampleBufferGetFormatDescription(sample)!
        let size = CMVideoFormatDescriptionGetDimensions(format)
        precondition(size.width == 96 && size.height == 64)
        precondition(CMSampleBufferGetPresentationTimeStamp(sample) == CMTime(value: 25, timescale: 1000))
        let decoded = Decoded()
        var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { opaque, _, status, _, pixel, _, _ in
            guard let opaque else { return }
            let result = Unmanaged<Decoded>.fromOpaque(opaque).takeUnretainedValue()
            result.error = status
            if let pixel {
                result.width = CVPixelBufferGetWidth(pixel)
                result.height = CVPixelBufferGetHeight(pixel)
            }
        }, decompressionOutputRefCon: Unmanaged.passUnretained(decoded).toOpaque())
        var session: VTDecompressionSession?
        let start = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: &callback, decompressionSessionOut: &session)
        precondition(start == noErr && session != nil)
        let decoder = session!
        defer { VTDecompressionSessionInvalidate(decoder) }
        var info = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [],
            frameRefcon: nil, infoFlagsOut: &info)
        precondition(status == noErr)
        VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        precondition(decoded.error == noErr && decoded.width == 96 && decoded.height == 64, "decoder did not deliver a frame")

        if let sliceTag {
            let units = try CallVideoSamples.units(bytes)
            let vcl = units.first { bytes[$0.lowerBound] & 0x1f == sliceTag }!
            let noConfiguration = Data([0, 0, 1]) + bytes.subdata(in: vcl)
            do {
                _ = try bridge.sample(.init(bytes: noConfiguration, codec: codec, timestamp: 26, orientation: 0, flags: 5))
                preconditionFailure("configuration reused after reset")
            } catch CallVideoError.missingKeyframe {}
        }
    }
}
