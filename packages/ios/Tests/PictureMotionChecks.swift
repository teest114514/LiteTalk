import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
private enum PictureMotionChecks {
    static func main() async throws {
        let small = png(width: 8, height: 6)
        let other = png(width: 9, height: 6)
        func frame(_ bytes: Data, delay: UInt32) -> PictureMotionPayload.Frame {
            .init(image: bytes, milliseconds: delay)
        }
        let frames = [frame(small, delay: 70), frame(small, delay: 140)]
        let motion = try await PicturePreviewPayload.motion(.init(frames: frames, cycles: 2)).presentation()
        precondition(motion.isAnimated && motion.images.count == 2 && motion.endTime == 0.42)
        precondition(motion.frameIndex(at: 0.06) == 0 && motion.frameIndex(at: 0.10) == 1)
        precondition(motion.frameIndex(at: 0.22) == 0 && motion.frameIndex(at: 1) == 1)
        let continuous = try await PicturePreviewPayload.motion(.init(frames: frames, cycles: nil)).presentation()
        precondition(continuous.endTime == nil && continuous.frameIndex(at: 0.43) == 0)
        let limited = try await PicturePreviewPayload.still(small, limited: true).presentation()
        precondition(limited.limited && !limited.isAnimated)

        for bad in [
            PictureMotionPayload(frames: frames, cycles: 0),
            PictureMotionPayload(frames: [frames[0], frame(other, delay: 140)], cycles: nil),
            PictureMotionPayload(frames: [frames[0], frame(small, delay: 0)], cycles: nil)
        ] {
            let rejected = try? await PicturePreviewPayload.motion(bad).presentation()
            precondition(rejected == nil)
        }
        print("Picture motion checks passed: frame timing, finite loops, first-frame fallback, and rejecting incompatible frame data.")
    }

    private static func png(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData()
        let encoder = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(encoder, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}
