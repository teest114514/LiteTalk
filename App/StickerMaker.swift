import AVFoundation
import CoreGraphics
import CoreTransferable
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct StickerSegment: Encodable, Sendable {
    let startMs: Int
    let durationMs: Int

    func fits(_ total: Int) -> Bool {
        startMs >= 0 && (1...10_000).contains(durationMs) && startMs <= total - durationMs
    }
}

struct PickedStickerImage: Transferable, Sendable {
    let data: Data
    let durationMs: Int

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try read($0.file) }
    }

    static func read(_ url: URL) throws -> Self {
        let bytes = try OutgoingFile.read(url).bytes
        guard let source = CGImageSourceCreateWithData(bytes as CFData,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(w), (1...16_384).contains(h), w * h <= 50_000_000
        else { throw StickerIssue.unsupported }
        let count = CGImageSourceGetCount(source)
        if type == UTType.gif.identifier {
            guard (1...1_000).contains(count), w * h * count <= 80_000_000,
                  bytes.count <= 12 * 1024 * 1024 else { throw StickerIssue.unsupported }
            if count == 1 { return .init(data: bytes, durationMs: 0) }
            var duration = 0
            for i in 0..<count {
                try Task.checkCancellation()
                let frame = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                let gif = frame?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let time = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                    ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
                guard time.isFinite, (0...655.35).contains(time) else { throw StickerIssue.unsupported }
                duration += Int((time * 1000).rounded())
            }
            return .init(data: bytes, durationMs: duration)
        }
        guard count == 1, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512
              ] as CFDictionary) else { throw StickerIssue.unsupported }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw StickerIssue.unsupported }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw StickerIssue.unsupported }
        return .init(data: data as Data, durationMs: 0)
    }
}

/// The file is staged in a protected, unique directory for this picker
/// selection only. Ownership keeps it alive until rendering finishes.
struct PickedStickerMovie: Transferable, @unchecked Sendable {
    private let clip: PrivateClip
    let durationMs: Int
    var localURL: URL { clip.url }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try await read($0.file) }
    }

    static func read(_ url: URL) async throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw StickerIssue.unsupported }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              (1...96 * 1024 * 1024).contains(before.st_size) else { throw StickerIssue.unsupported }
        let clip = try PrivateClip(movieExtension: url.pathExtension.lowercased() == "mov" ? "mov" : "mp4")
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #endif
        guard FileManager.default.createFile(atPath: clip.url.path, contents: nil, attributes: attributes)
        else { throw StickerIssue.unsupported }
        do {
            let output = try FileHandle(forWritingTo: clip.url)
            defer { try? output.close() }
            var remaining = Int(before.st_size)
            while remaining > 0 {
                try Task.checkCancellation()
                guard let batch = try input.read(upToCount: min(remaining, 256 * 1024)),
                      !batch.isEmpty else { throw StickerIssue.unsupported }
                try output.write(contentsOf: batch)
                remaining -= batch.count
            }
            var after = stat()
            guard fstat(fd, &after) == 0, after.st_size == before.st_size,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw StickerIssue.unsupported }
        }
        let asset = clip.asset
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, (0.1...900).contains(seconds),
              try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw StickerIssue.unsupported }
        return .init(clip: clip, durationMs: Int((seconds * 1000).rounded(.down)))
    }

    func gif(in segment: StickerSegment, edge: Int, fps: Int) async throws -> Data {
        guard segment.fits(durationMs), [160, 240, 320].contains(edge), [4, 6, 10, 12].contains(fps)
        else { throw StickerIssue.unsupported }
        let ticks = (segment.durationMs + 5) / 10
        let frames = (segment.durationMs * fps + 999) / 1000
        guard (1...60).contains(frames), ticks >= frames * 4 else { throw StickerIssue.unsupported }
        let generator = AVAssetImageGenerator(asset: clip.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: edge, height: edge)
        let tolerance = CMTime(value: 30, timescale: 1000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, frames, nil)
        else { throw StickerIssue.unsupported }
        CGImageDestinationSetProperties(target, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for frame in 0..<frames {
            try Task.checkCancellation()
            let fraction = (Double(frame) + 0.5) / Double(frames)
            let time = (Double(segment.startMs) + Double(segment.durationMs) * fraction) / 1000
            let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60_000)).image
            let delay = Double((frame + 1) * ticks / frames - frame * ticks / frames) / 100
            CGImageDestinationAddImage(target, image, [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay
            ]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(target), data.length <= 12 * 1024 * 1024
        else { throw StickerIssue.unsupported }
        return data as Data
    }
}

enum StickerMaker {
    private struct Options: Encodable { let edge: Int; let trim: StickerSegment? }

    static func render(_ data: Data, edge: Int, trim: StickerSegment? = nil) throws -> OutgoingSticker {
        try Task.checkCancellation()
        let control = try JSONEncoder().encode(Options(edge: edge, trim: trim))
        let reply = control.withUnsafeBytes { raw in
            data.withUnsafeBytes { bytes in
                xm_make_sticker(raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                    bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        }
        defer { xm_session_reply_free(reply) }
        try Task.checkCancellation()
        guard let bytes = reply.bytes, (1...OutgoingSticker.maxBytes).contains(reply.len)
        else { throw StickerIssue.unsupported }
        return try OutgoingSticker(Data(bytes: bytes, count: reply.len))
    }
}
