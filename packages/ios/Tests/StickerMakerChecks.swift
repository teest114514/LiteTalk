import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
enum StickerMakerChecks {
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("xiaomei-maker-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }

        let context = CGContext(data: nil, width: 460, height: 230, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 0.8)
        context.fill(CGRect(x: 0, y: 0, width: 460, height: 230))
        let png = temp.appendingPathComponent("still.png")
        let target = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(target, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(target))
        let image = try PickedStickerImage.read(png)
        let still = try StickerMaker.render(image.data, edge: 160)
        precondition(image.durationMs == 0 && still.frames.images.count == 1 &&
                     still.frames.images[0].width == 160 && still.frames.images[0].height == 80)
        precondition((try? StickerMaker.render(image.data, edge: 161)) == nil)

        let builtin = try OutgoingSticker.builtin(0)
        let gif = temp.appendingPathComponent("animation.gif")
        try builtin.original.write(to: gif)
        let animation = try PickedStickerImage.read(gif)
        precondition(animation.durationMs == 880)
        let cut = try StickerMaker.render(animation.data, edge: 240,
                    trim: StickerSegment(startMs: 110, durationMs: 330))
        precondition(cut.frames.images.count == 3 && abs(cut.frames.duration - 0.33) < 0.02)
        let invalid = StickerSegment(startMs: 800, durationMs: 110)
        precondition(!invalid.fits(animation.durationMs) &&
                     (try? StickerMaker.render(animation.data, edge: 240, trim: invalid)) == nil)

        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let symlink = temp.appendingPathComponent("symlink.mp4")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: source)
        let forbidden = try? await PickedStickerMovie.read(symlink)
        precondition(forbidden == nil)
        let stagedURL = try await videoCheck(source)
        precondition(!FileManager.default.fileExists(atPath: stagedURL.path))
        print("Sticker maker checks passed: still image, GIF timing, local movie samples, symlink rejection and cleanup.")
    }

    private static func videoCheck(_ url: URL) async throws -> URL {
        let movie = try await PickedStickerMovie.read(url)
        precondition(movie.durationMs >= 900 && movie.localURL != url)
        let segment = StickerSegment(startMs: 50, durationMs: 800)
        let sampled = try await movie.gif(in: segment, edge: 160, fps: 6)
        let result = try StickerMaker.render(sampled, edge: 160)
        precondition(result.frames.images.count == 5 && abs(result.frames.duration - 0.8) < 0.02)
        let invalid = try? await movie.gif(in: StickerSegment(startMs: movie.durationMs, durationMs: 100),
                                          edge: 160, fps: 6)
        precondition(invalid == nil)
        return movie.localURL
    }
}
