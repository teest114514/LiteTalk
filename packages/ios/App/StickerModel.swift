import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct AttachedSticker: Codable, Equatable {
    let digest: String?
    let protectedPacket: Data?
    var hasThumbnail: Bool? = nil
    var thumbnailOnlyPacket: Data? = nil
    var hasBlockedAddress: Bool? = nil

    var thumbnailPacket: Data? { hasThumbnail == true ? (protectedPacket ?? thumbnailOnlyPacket) : nil }
    var hasRenderableSource: Bool { protectedPacket != nil || thumbnailPacket != nil }
    var packetBytes: Int { protectedPacket?.count ?? thumbnailOnlyPacket?.count ?? 0 }

    var isValid: Bool {
        func bounded(_ packet: Data) -> Bool { (1...24 * 1024).contains(packet.count) }
        return (digest.map(Self.validDigest) ?? true) &&
            (protectedPacket.map { digest != nil && bounded($0) } ?? true) &&
            (thumbnailPacket.map(bounded) ?? (hasThumbnail == nil)) &&
            (thumbnailOnlyPacket == nil || (protectedPacket == nil && hasThumbnail == true)) &&
            (hasBlockedAddress == nil || (hasBlockedAddress == true && !hasRenderableSource))
    }

    func enriches(_ previous: Self) -> Bool {
        guard isValid, previous.isValid, self != previous,
              previous.digest == nil || digest == previous.digest,
              previous.protectedPacket == nil || protectedPacket == previous.protectedPacket,
              previous.thumbnailPacket == nil || thumbnailPacket == previous.thumbnailPacket
        else { return false }
        return (protectedPacket != nil && previous.protectedPacket == nil) ||
               (thumbnailPacket != nil && previous.thumbnailPacket == nil) ||
               (hasBlockedAddress == true && previous.hasBlockedAddress == nil)
    }

    static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 32 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func identity(_ bytes: Data) -> String {
        Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

/// Stable local errors only: never show a transport URL, key or raw response.
enum StickerDownloadIssue: UInt8, Error, Equatable {
    case noSource = 1, download = 2, integrity = 3, format = 4, cancelled = 5, addressNotApproved = 6, expired = 7
    case busy = 8, timeout = 9

    var shouldRetry: Bool { self == .busy || self == .timeout }

    var title: String {
        switch self {
        case .noSource: String(localized: "没有可用来源")
        case .download: String(localized: "表情下载失败")
        case .integrity: String(localized: "表情校验失败")
        case .format: String(localized: "表情格式不支持")
        case .cancelled: String(localized: "表情加载已停止")
        case .addressNotApproved: String(localized: "无法安全访问表情来源")
        case .expired: String(localized: "表情来源已过期")
        case .busy: String(localized: "表情服务繁忙，请稍后重试")
        case .timeout: String(localized: "表情下载超时")
        }
    }

    static func strongest(_ first: Self, _ second: Self) -> Self {
        func rank(_ error: Self) -> Int {
            switch error {
            case .noSource: 0
            case .expired: 1
            case .addressNotApproved: 2
            case .download: 3
            case .busy: 4
            case .timeout: 5
            case .integrity: 6
            case .format: 7
            case .cancelled: 8
            }
        }
        return rank(first) >= rank(second) ? first : second
    }

    static func classify(_ error: any Error) -> Self {
        if let traced = error as? StickerReadFailure { return traced.issue }
        if error is CancellationError { return .cancelled }
        if error is StickerIssue { return .format }
        return error as? Self ?? .download
    }
}

struct StickerReadFailure: Error {
    let issue: StickerDownloadIssue
    let attempts: [DownloadDiagnostic.Attempt]
}

/// Only verified raw originals, for this account and the exact message.
/// Not an archive: iOS can purge cache files, and recall removes the copy.
struct VerifiedStickerCache: Sendable {
    static let maxFiles = 96
    static let maxBytes = 32 * 1024 * 1024
    static let maxAge: TimeInterval = 14 * 24 * 3600

    let root: URL

    static func appCache(account: String) throws -> Self {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        return .init(root: caches.appendingPathComponent("XiaoeMeiVerifiedStickers", isDirectory: true)
            .appendingPathComponent(hash(account), isDirectory: true))
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func url(_ key: MessageKey) -> URL {
        root.appendingPathComponent(Self.hash("\(key.threadID.utf8.count):\(key.threadID)\(key.serverOrLocalID)"))
            .appendingPathExtension("xms")
    }

    func load(_ key: MessageKey, digest: String, length: UInt64, now: Date = .now) -> Data? {
        guard AttachedSticker.validDigest(digest), (1...UInt64(StickerFrames.receiveLimit)).contains(length) else { return nil }
        let file = url(key)
        let fd = file.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size == Int64(length) else { return nil }
        let age = now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)
        guard (0...Self.maxAge).contains(age),
              let bytes = try? handle.read(upToCount: Int(length) + 1), bytes.count == Int(length),
              AttachedSticker.identity(bytes) == digest else { return nil }
        return bytes
    }

    func save(_ bytes: Data, key: MessageKey, digest: String, length: UInt64) throws {
        guard (1...StickerFrames.receiveLimit).contains(bytes.count), UInt64(bytes.count) == length,
              AttachedSticker.validDigest(digest), AttachedSticker.identity(bytes) == digest else {
            throw StickerDownloadIssue.integrity
        }
        let fm = FileManager.default
        #if os(iOS)
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        try bytes.write(to: url(key), options: [.atomic, .completeFileProtection])
        #else
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: url(key), options: .atomic)
        #endif
        prune(now: .now)
    }

    func remove(_ key: MessageKey) throws {
        do { try FileManager.default.removeItem(at: url(key)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: root) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    private func prune(now: Date) {
        let fm = FileManager.default
        let fields: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let urls = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: fields)) ?? []
        let entries = urls.compactMap { file -> (URL, Date, Int)? in
            guard file.pathExtension == "xms", let values = try? file.resourceValues(forKeys: Set(fields)),
                  values.isRegularFile == true, let date = values.contentModificationDate,
                  let bytes = values.fileSize, (1...StickerFrames.receiveLimit).contains(bytes) else { return nil }
            return (file, date, bytes)
        }.sorted { $0.1 > $1.1 }
        var remaining = Self.maxBytes
        for (index, entry) in entries.enumerated() {
            if index < Self.maxFiles, entry.2 <= remaining, now.timeIntervalSince(entry.1) <= Self.maxAge {
                remaining -= entry.2
            } else {
                try? fm.removeItem(at: entry.0)
            }
        }
    }
}

enum StickerIssue: Error { case unsupported }

/// CGImages are immutable. Store the individual frame intervals rather than
/// flattening a variable-rate GIF into equally timed frames.
struct StickerFrames: @unchecked Sendable {
    let images: [CGImage]
    let ends: [Double]
    var cycles: Int? = nil
    var duration: Double { ends.last ?? 0 }

    func frameIndex(at elapsed: TimeInterval) -> Int {
        guard ends.count > 1, elapsed.isFinite, elapsed >= 0, duration > 0 else { return 0 }
        if let cycles, elapsed >= duration * Double(cycles) { return ends.count - 1 }
        let position = elapsed.truncatingRemainder(dividingBy: duration)
        return ends.firstIndex(where: { $0 > position }) ?? 0
    }

    static let receiveLimit = 2 * 1024 * 1024

    static func decode(_ bytes: Data, onlyGIF: Bool, maxDisplayEdge: Int = 512) throws -> StickerFrames {
        guard !bytes.isEmpty, bytes.count <= receiveLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String? else { throw StickerIssue.unsupported }
        if onlyGIF && type != UTType.gif.identifier { throw StickerIssue.unsupported }
        guard [UTType.gif.identifier, UTType.webP.identifier, UTType.png.identifier, UTType.jpeg.identifier].contains(type),
              CGImageSourceGetStatus(source) == .statusComplete, (1...512).contains(maxDisplayEdge)
        else { throw StickerIssue.unsupported }
        let count = CGImageSourceGetCount(source)
        guard (1...(onlyGIF ? 60 : 120)).contains(count) else { throw StickerIssue.unsupported }
        // Keep the retained decoded frames within the same mobile memory
        // budget even when the source has a larger canvas or more frames.
        let displayEdge = onlyGIF ? maxDisplayEdge :
            min(maxDisplayEdge, Int(sqrt(Double(12_000_000 / count))))
        let sourceEdge = onlyGIF ? 512 : 4096
        let sourcePixels = onlyGIF ? 12_000_000 : 100_000_000
        let isWebP = type == UTType.webP.identifier
        let formatKey = isWebP ? kCGImagePropertyWebPDictionary : kCGImagePropertyGIFDictionary
        let loopKey = isWebP ? kCGImagePropertyWebPLoopCount : kCGImagePropertyGIFLoopCount
        let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let loops = (properties?[formatKey] as? [CFString: Any])?[loopKey] as? Int
        let cycles: Int? = if let loops { loops == 0 ? nil : min(65_535, max(1, loops)) } else { 1 }
        var pixels = 0
        var ends: [Double] = []
        var images: [CGImage] = []
        for index in 0..<count {
            try Task.checkCancellation()
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...sourceEdge).contains(width), (1...sourceEdge).contains(height),
                  width * height <= (count == 1 ? 16_000_000 : 4_000_000) else { throw StickerIssue.unsupported }
            pixels += width * height
            guard pixels <= sourcePixels,
                  let frame = CGImageSourceCreateImageAtIndex(source, index,
                    [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  (1...sourceEdge).contains(frame.width), (1...sourceEdge).contains(frame.height),
                  frame.width * frame.height <= (count == 1 ? 16_000_000 : 4_000_000),
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { throw StickerIssue.unsupported }
            let timing = props[formatKey] as? [CFString: Any]
            let unclamped = isWebP ? kCGImagePropertyWebPUnclampedDelayTime : kCGImagePropertyGIFUnclampedDelayTime
            let clamped = isWebP ? kCGImagePropertyWebPDelayTime : kCGImagePropertyGIFDelayTime
            let delay = (timing?[unclamped] as? Double) ?? (timing?[clamped] as? Double) ?? 0.12
            let interval = delay.isFinite ? max(0.04, min(3, delay)) : 0.12
            images.append(try fitFrame(frame, edge: displayEdge))
            ends.append((ends.last ?? 0) + interval)
        }
        return .init(images: images, ends: ends, cycles: cycles)
    }

    static func presentation(_ bytes: Data, maxDisplayEdge: Int = 512) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if !isWXGF(bytes) {
                do { return try decode(bytes, onlyGIF: false, maxDisplayEdge: maxDisplayEdge) }
                catch StickerIssue.unsupported { try Task.checkCancellation() }
            }
            // Use a validated still for WXGF, an ImageIO incompatibility, or
            // an animation outside the playback budget. Never alter the original.
            let reply = bytes.withUnsafeBytes { buffer in
                let raw = buffer.bindMemory(to: UInt8.self)
                return xm_sticker_still_preview(raw.baseAddress, raw.count)
            }
            defer { xm_session_reply_free(reply) }
            try Task.checkCancellation()
            guard let buffer = reply.bytes, (1...receiveLimit).contains(reply.len)
            else { throw StickerIssue.unsupported }
            return try decode(Data(bytes: buffer, count: reply.len), onlyGIF: false, maxDisplayEdge: maxDisplayEdge)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func fitFrame(_ frame: CGImage, edge: Int) throws -> CGImage {
        let longest = max(frame.width, frame.height)
        guard longest > edge else { return frame }
        let width = max(1, frame.width * edge / longest)
        let height = max(1, frame.height * edge / longest)
        guard let target = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw StickerIssue.unsupported }
        target.interpolationQuality = .medium
        target.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = target.makeImage() else { throw StickerIssue.unsupported }
        return small
    }

    static func isWXGF(_ bytes: Data) -> Bool { bytes.starts(with: Data("wxgf".utf8)) }

    static func isWebP(_ bytes: Data) -> Bool {
        bytes.count >= 12 && bytes.starts(with: Data("RIFF".utf8)) &&
            bytes.dropFirst(8).starts(with: Data("WEBP".utf8))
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
