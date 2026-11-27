import CoreMedia
import Foundation
import VideoToolbox

private final class CaptureResult: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func set(_ data: Data?) { lock.lock(); self.data = data; lock.unlock() }
    func get() -> Data? { lock.lock(); defer { lock.unlock() }; return data }
}

@main
private enum CallCameraChecks {
    static func main() throws {
        var backing: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, 96, 64,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &backing) == kCVReturnSuccess)
        let pixel = backing!
        precondition(CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess)
        for plane in 0..<CVPixelBufferGetPlaneCount(pixel) {
            let size = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane) * CVPixelBufferGetHeightOfPlane(pixel, plane)
            CVPixelBufferGetBaseAddressOfPlane(pixel, plane)!.initializeMemory(as: UInt8.self,
                repeating: plane == 0 ? 82 : 128, count: size)
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        for codec in [CallVideoFrame.Codec.h264, .hevc] {
            let encoder = try CallVideoEncoder(codec: codec, width: 96, height: 64)
            let result = CaptureResult()
            precondition(encoder.encode(pixel, time: .zero, forceIDR: true) { result.set($0) })
            encoder.finish()
            guard let bytes = result.get() else { preconditionFailure("encoder emitted no IDR") }
            var source = CallVideoSamples()
            let sample = try source.sample(.init(bytes: bytes, codec: codec, timestamp: 1, orientation: 1, flags: 7))
            let format = CMSampleBufferGetFormatDescription(sample)!
            let mapper = CVPixelBufferGetWidth(pixel)
            precondition(CMVideoFormatDescriptionGetDimensions(format).width == Int32(mapper))
            let output = CaptureResult()
            var decoder: VTDecompressionSession?
            precondition(VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil,
                decompressionSessionOut: &decoder) == noErr)
            defer { VTDecompressionSessionInvalidate(decoder!) }
            precondition(VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [],
                infoFlagsOut: nil) { status, _, image, _, _ in
                    if status == noErr, let image, CVPixelBufferGetWidth(image) == 96, CVPixelBufferGetHeight(image) == 64 {
                        output.set(Data([1]))
                    }
                } == noErr)
            VTDecompressionSessionWaitForAsynchronousFrames(decoder!)
            precondition(output.get() == Data([1]), "encoded camera unit could not be played")
        }
        print("Call camera checks passed: native H.264 and HEVC encode → Annex-B → decode.")
    }
}
