import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct AttachedSticker: Codable, Equatable {
    let digest: String?
    let protectedPacket: Data?

    var isValid: Bool {
        (digest.map { Self.validDigest($0) } ?? true) &&
            (protectedPacket.map { digest != nil && !$0.isEmpty && $0.count <= 24 * 1024 } ?? true)
    }

    static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 32 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func identity(_ bytes: Data) -> String {
        Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

enum StickerIssue: Error { case unsupported }

/// CGImages are immutable. Store the individual frame intervals rather than
/// flattening a variable-rate GIF into equally timed frames.
struct StickerFrames: @unchecked Sendable {
    let images: [CGImage]
    let ends: [Double]
    var duration: Double { ends.last ?? 0 }

    static let receiveLimit = 2 * 1024 * 1024

    static func decode(_ bytes: Data, onlyGIF: Bool) throws -> StickerFrames {
        guard !bytes.isEmpty, bytes.count <= receiveLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String? else { throw StickerIssue.unsupported }
        if onlyGIF && type != UTType.gif.identifier { throw StickerIssue.unsupported }
        guard [UTType.gif.identifier, UTType.png.identifier, UTType.jpeg.identifier].contains(type),
              CGImageSourceGetStatus(source) == .statusComplete else { throw StickerIssue.unsupported }
        let count = CGImageSourceGetCount(source)
        guard (1...60).contains(count) else { throw StickerIssue.unsupported }
        var pixels = 0
        var ends: [Double] = []
        var images: [CGImage] = []
        for index in 0..<count {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...512).contains(width), (1...512).contains(height) else { throw StickerIssue.unsupported }
            pixels += width * height
            guard pixels <= 12_000_000,
                  let frame = CGImageSourceCreateImageAtIndex(source, index,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  (1...512).contains(frame.width), (1...512).contains(frame.height),
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { throw StickerIssue.unsupported }
            let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.12
            let interval = delay.isFinite ? max(0.04, min(3, delay)) : 0.12
            images.append(frame)
            ends.append((ends.last ?? 0) + interval)
        }
        return .init(images: images, ends: ends)
    }
}

struct OutgoingSticker: Identifiable, Sendable {
    static let maxBytes = 512 * 1024
    let id: String
    let original: Data
    let frames: StickerFrames

    init(_ bytes: Data) throws {
        guard bytes.count <= Self.maxBytes, bytes.last == 0x3b else { throw StickerIssue.unsupported }
        frames = try StickerFrames.decode(bytes, onlyGIF: true)
        id = AttachedSticker.identity(bytes)
        original = bytes
    }

    static func builtin(_ index: UInt8) throws -> OutgoingSticker {
        let bytes = try RustSync.result(maximum: maxBytes) { xm_builtin_sticker(index, $0, $1) }
        return try .init(bytes)
    }

    static func read(_ url: URL) throws -> OutgoingSticker {
        try .init(OutgoingFile.read(url, limit: Self.maxBytes).bytes)
    }
}

/// An exact, verified original and a small, independently encoded visual
/// preview. Only the active grant keeps these in memory.
struct LocalMCPStickerAsset: Sendable {
    let digest: String
    let sha256: String
    let original: Data
    let preview: Data
    let mime: String
    let frameCount: Int

    var fileExtension: String {
        switch mime {
        case "image/gif": "gif"
        case "image/png": "png"
        default: "jpg"
        }
    }

    init(_ data: Data, expected: String) throws {
        try Task.checkCancellation()
        guard (1...StickerFrames.receiveLimit).contains(data.count), AttachedSticker.identity(data) == expected,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?
        else { throw StickerIssue.unsupported }
        switch type {
        case UTType.gif.identifier: mime = "image/gif"
        case UTType.png.identifier: mime = "image/png"
        case UTType.jpeg.identifier: mime = "image/jpeg"
        default: throw StickerIssue.unsupported
        }
        let frames = try StickerFrames.decode(data, onlyGIF: false)
        frameCount = frames.images.count
        preview = try Self.contactSheet(frames.images)
        digest = expected
        sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        original = data
    }

    private static func contactSheet(_ images: [CGImage]) throws -> Data {
        let count = min(4, images.count)
        for cell in [112, 80, 56] {
            try Task.checkCancellation()
            guard count > 0, let context = CGContext(data: nil, width: cell * count, height: cell,
                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw StickerIssue.unsupported }
            context.interpolationQuality = .medium
            for tile in 0..<count {
                let index = count == 1 ? 0 : tile * (images.count - 1) / (count - 1)
                let image = images[index]
                let scale = CGFloat(cell - 6) / CGFloat(max(image.width, image.height))
                let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
                context.draw(image, in: CGRect(x: CGFloat(tile * cell) + (CGFloat(cell) - width) / 2,
                                               y: (CGFloat(cell) - height) / 2, width: width, height: height))
            }
            let bytes = NSMutableData()
            guard let sheet = context.makeImage(), let target = CGImageDestinationCreateWithData(bytes,
                       UTType.png.identifier as CFString, 1, nil) else { throw StickerIssue.unsupported }
            CGImageDestinationAddImage(target, sheet, nil)
            if CGImageDestinationFinalize(target), (1...64 * 1024).contains(bytes.length) { return bytes as Data }
        }
        throw StickerIssue.unsupported
    }
}

struct StickerSubmission {
    let delivery: TextDelivery
    let sticker: OutgoingSticker
    let confirmedRecipient: String
}

@MainActor
protocol StickerSubmissionDriver {
    var account: String { get }
    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: StickerSubmissionDriver {
    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        return .simulated
    }
}
