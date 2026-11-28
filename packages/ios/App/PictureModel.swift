import Foundation
import CoreTransferable
import ImageIO
import UniformTypeIdentifiers

enum PictureVariant: String, Codable, CaseIterable, Identifiable, Hashable {
    case standard, thumbnail, original

    var id: Self { self }

    var title: String {
        switch self {
        case .standard: String(localized: "清晰版")
        case .thumbnail: String(localized: "缩略图")
        case .original: String(localized: "原图预览")
        }
    }
}

struct AttachedPicture: Codable, Equatable {
    let variants: [PictureVariant]
    // Opaque authenticated AddMsg. Never present this data to the UI or copy
    // it to a share sheet. The account inbox uses complete file protection.
    let protectedPacket: Data?

    var isValid: Bool {
        Set(variants).count == variants.count && variants.count <= 3 &&
            (variants.isEmpty ? protectedPacket == nil :
                (protectedPacket.map { !$0.isEmpty && $0.count <= 24 * 1024 } ?? false))
    }

    func enriches(_ previous: Self) -> Bool {
        isValid && protectedPacket != nil && variants.count > previous.variants.count
            && previous.variants.allSatisfy(variants.contains)
            && (previous.protectedPacket.map { $0 == protectedPacket } ?? true)
    }
}

struct PictureMotionPayload: Codable, Sendable {
    struct Frame: Codable, Sendable {
        let image: Data
        let milliseconds: UInt32
    }
    let frames: [Frame]
    let cycles: UInt32?
}

enum PicturePreviewPayload: Codable, Sendable {
    case still(Data, limited: Bool)
    case motion(PictureMotionPayload)

    func presentation() async throws -> PicturePresentation {
        let worker = Task.detached(priority: .userInitiated) { try self.decode() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func decode() throws -> PicturePresentation {
        try Task.checkCancellation()
        switch self {
        case .still(let bytes, let limited):
            return .init(images: [try Self.decodeFrame(bytes, maxEdge: 1440)], ends: [],
                         cycles: nil, limited: limited)
        case .motion(let motion):
            guard (2...120).contains(motion.frames.count), motion.cycles != 0 else {
                throw PhotoImportError.unsupported
            }
            var images: [CGImage] = []
            var ends: [UInt64] = []
            var bytes = 0
            var pixels = 0
            for frame in motion.frames {
                try Task.checkCancellation()
                bytes += frame.image.count
                guard bytes <= 1024 * 1024, frame.milliseconds >= 20 else { throw PhotoImportError.unsupported }
                let decoded = try Self.decodeFrame(frame.image, maxEdge: 640)
                pixels += decoded.width * decoded.height
                guard pixels <= 6_000_000,
                      images.first.map({ $0.width == decoded.width && $0.height == decoded.height }) ?? true
                else { throw PhotoImportError.unsupported }
                images.append(decoded)
                ends.append((ends.last ?? 0) + UInt64(frame.milliseconds))
            }
            return .init(images: images, ends: ends, cycles: motion.cycles, limited: false)
        }
    }

    private static func decodeFrame(_ data: Data, maxEdge: Int) throws -> CGImage {
        let flags = [kCGImageSourceShouldCache: false] as CFDictionary
        guard (1...1024 * 1024).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, flags),
              let format = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier].contains(format),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...maxEdge).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...maxEdge).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              frame.width == width, frame.height == height else { throw PhotoImportError.unsupported }
        return frame
    }
}

/// Each frame is a complete immutable canvas. Variable-rate animation and
/// finite loop count survive transport without reinterpreting source metadata.
struct PicturePresentation: @unchecked Sendable {
    let images: [CGImage]
    let ends: [UInt64]
    let cycles: UInt32?
    let limited: Bool

    var isAnimated: Bool { images.count > 1 }
    var endTime: TimeInterval? {
        guard let duration = ends.last, let cycles else { return nil }
        return Double(duration) * Double(cycles) / 1000
    }

    func frameIndex(at elapsed: TimeInterval) -> Int {
        guard isAnimated, elapsed.isFinite, elapsed >= 0, let duration = ends.last, duration > 0 else { return 0 }
        if let endTime, elapsed >= endTime { return images.count - 1 }
        let position = (elapsed * 1000).truncatingRemainder(dividingBy: Double(duration))
        return ends.firstIndex { Double($0) > position } ?? 0
    }
}

struct OriginalPictureReceipt: Decodable {
    enum Format: String, Decodable, Sendable { case jpg, png, gif, webp, wxgf }
    let file: AttachmentReceipt
    let format: Format
}

enum OriginalPictureOffer: Equatable, Sendable {
    case known(UInt64)
    case unannounced

    init?(bridgeCode: UInt64) {
        if bridgeCode == .max { self = .unannounced }
        else if (1...StagedOriginalPicture.maxBytes).contains(bridgeCode) { self = .known(bridgeCode) }
        else { return nil }
    }

    var expectedBytes: UInt64? {
        if case .known(let count) = self { return count }
        return nil
    }

    var boundary: AttachmentStaging.Boundary {
        switch self {
        case .known(let count): return .exact(count)
        case .unannounced: return .atMost(StagedOriginalPicture.maxBytes)
        }
    }
}

/// The private owner follows the inspected file through rename and export.
/// Neither the decoded display image nor a second file is used for export.
struct StagedOriginalPicture: Identifiable, Sendable {
    static let maxBytes: UInt64 = 25 * 1024 * 1024
    static let maxOriginalPreviewBytes: UInt64 = 12 * 1024 * 1024
    static let stagingName = "picture.part"

    let staging: AttachmentStaging
    let url: URL
    let format: OriginalPictureReceipt.Format
    let byteCount: UInt64
    var id: UUID { staging.id }
    var ready: Bool { staging.ready(at: url, confirmedBytes: byteCount) }

    /// Derive a bounded display copy without altering the verified original.
    func displayStill() async -> Data? {
        let worker = Task.detached(priority: .utility) {
            guard !Task.isCancelled, self.ready, self.format != .wxgf,
                  let source = CGImageSourceCreateWithURL(self.url as CFURL,
                        [kCGImageSourceShouldCache: false] as CFDictionary),
                  let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 640
                  ] as CFDictionary), !Task.isCancelled, self.ready else { return nil as Data? }
            let out = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(writer, frame, nil)
            return CGImageDestinationFinalize(writer) && (1...1024 * 1024).contains(out.length)
                ? out as Data : nil
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    static func prepare(_ offer: OriginalPictureOffer) throws -> AttachmentStaging {
        let boundary = offer.boundary
        guard (1...maxBytes).contains(boundary.limit) else { throw FileChoiceError.tooLarge }
        return try AttachmentStaging(name: stagingName, boundary: boundary, readable: true)
    }

    init(staging: AttachmentStaging, receipt: OriginalPictureReceipt) throws {
        let count = receipt.file.byteCount
        guard staging.name == Self.stagingName, receipt.file.isValid,
              (1...Self.maxBytes).contains(count),
              staging.ready(at: staging.url, confirmedBytes: count) else { throw FileChoiceError.changed }
        let checked = staging.url.deletingLastPathComponent()
            .appendingPathComponent("原图." + receipt.format.rawValue)
        try FileManager.default.moveItem(at: staging.url, to: checked)
        guard staging.ready(at: checked, confirmedBytes: count) else { throw FileChoiceError.changed }
        self.staging = staging
        self.url = checked
        self.format = receipt.format
        self.byteCount = count
    }
}

/// The exact mobile JPEG shown in the review screen. Never persisted by the
/// inbox. The bridge validates it again before performing any upload.
struct OutgoingPicture: Sendable {
    static let maxBytes = 4 * 1024 * 1024
    static let maxOriginalBytes: UInt64 = 25 * 1024 * 1024 - 17
    let jpeg: Data
    let original: DiskOutgoingFile?
    let convertedToJPEG: Bool

    init?(jpeg: Data, original: DiskOutgoingFile? = nil, convertedToJPEG: Bool = false) {
        guard jpeg.count >= 4, jpeg.count <= Self.maxBytes,
              jpeg.starts(with: [0xff, 0xd8, 0xff]), jpeg.suffix(2) == Data([0xff, 0xd9]),
              !convertedToJPEG || original != nil,
              original.map({ $0.staging.name == "photo.jpg" &&
                  OriginalPhotoSource(bytes: $0.staging.expectedBytes, sha256: $0.sha256).isValid }) ?? true
        else { return nil }
        self.jpeg = jpeg
        self.original = original
        self.convertedToJPEG = convertedToJPEG
    }

    var originalSource: OriginalPhotoSource? {
        original.map { .init(bytes: $0.staging.expectedBytes, sha256: $0.sha256) }
    }

    /// Exact outgoing JPEG and quality; original sends also bind the full JPEG.
    var retryFingerprint: String {
        let preview = MCPFileIdentity.digest(jpeg)
        let source = originalSource.map { "original:\($0.bytes):\($0.sha256)" } ?? "standard"
        return MCPFileIdentity.digest(Data("xiaomei.manual-photo.v1:\(source):\(preview)".utf8))
    }
}

struct OriginalPhotoSource: Codable, Equatable {
    let bytes: UInt64
    let sha256: String

    var isValid: Bool {
        (1...OutgoingPicture.maxOriginalBytes).contains(bytes) && sha256.utf8.count == 64 &&
            sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct FailedPictureRetry: Equatable, Identifiable {
    let key: MessageKey
    let original: TextDelivery
    let fingerprint: String
    let originalSource: OriginalPhotoSource?
    var id: MessageKey { key }

    func matches(_ picture: OutgoingPicture) -> Bool {
        originalSource == picture.originalSource && (picture.original?.staging.ready ?? true) &&
            fingerprint == picture.retryFingerprint
    }
}

struct PictureSubmission {
    let delivery: TextDelivery
    let picture: OutgoingPicture
    let confirmedRecipient: String
}

enum MCPPictureQuality: String, Sendable {
    case standard, original

    var title: String { self == .original ? "原图" : "压缩照片" }

    func fingerprint(_ identity: MCPFileIdentity) -> String {
        MCPFileIdentity.digest(Data(("xiaomei.mcp-image.v1\u{0}" + rawValue + "\u{0}" + identity.fingerprint).utf8))
    }
}

/// Prepared only on the phone after the owner chooses to preview. Keeps
/// the checked JPEG and its preview together; the client cannot supply one
/// image for review and a different image for submission.
struct MCPPreparedPicture: @unchecked Sendable {
    let identity: MCPFileIdentity
    let quality: MCPPictureQuality
    let photo: PickedPhoto
    let thumbnail: CGImage

    private init(identity: MCPFileIdentity, quality: MCPPictureQuality, photo: PickedPhoto, thumbnail: CGImage) {
        self.identity = identity
        self.quality = quality
        self.photo = photo
        self.thumbnail = thumbnail
    }

    static func prepare(_ file: OutgoingFile, identity: MCPFileIdentity, quality: MCPPictureQuality) throws -> Self {
        try Task.checkCancellation()
        guard identity.matches(file),
              let source = CGImageSourceCreateWithData(file.bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete
        else { throw PhotoImportError.unsupported }
        let still = try PickedPhoto.stillImage(source, edgeLimit: 8192, pixelLimit: 16_777_216)
        let photo: PickedPhoto
        if quality == .original {
            let staging = try AttachmentStaging(name: "photo.jpg", boundary: .exact(UInt64(identity.count)), readable: false)
            try staging.writeVerifiedPayload(file.bytes, maximum: MCPFileIdentity.maximumBytes)
            photo = try PickedOriginalPhoto.importStagedImage(.init(staging: staging, sha256: identity.sha256))
        } else {
            photo = try PickedPhoto.display(still.source, firstFrameOnly: still.firstFrameOnly)
        }
        try Task.checkCancellation()
        guard let thumbnail = PickedPhoto.reviewThumbnail(photo.picture.jpeg) else { throw PhotoImportError.unsupported }
        return .init(identity: identity, quality: quality, photo: photo, thumbnail: thumbnail)
    }
}

@MainActor
protocol PictureSubmissionDriver {
    var account: String { get }
    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: PictureSubmissionDriver {
    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient,
              intent.picture.original == nil else { return .notSubmitted }
        return .simulated
    }
}

enum PhotoImportError: Error { case unsupported }

struct PickedPhoto: Transferable, Identifiable {
    let id = UUID()
    let picture: OutgoingPicture
    let firstFrameOnly: Bool

    init(picture: OutgoingPicture, firstFrameOnly: Bool = false) {
        self.picture = picture
        self.firstFrameOnly = firstFrameOnly
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try importImage(received.file)
        }
    }

    static func reviewThumbnail(_ jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData,
                                                     [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return scaled(source, edge: 432)
    }

    /// Reads the picker-granted temporary file only while it is available.
    /// ImageIO downsamples before creating a bitmap and applies orientation.
    static func importImage(_ url: URL) throws -> PickedPhoto {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize,
              (1...(50 * 1024 * 1024)).contains(size) else { throw PhotoImportError.unsupported }
        let still = try stillImage(url, edgeLimit: 16384, pixelLimit: 50_000_000)
        return try display(still.source, firstFrameOnly: still.firstFrameOnly)
    }

    fileprivate static func stillImage(_ url: URL, edgeLimit: Int, pixelLimit: Int) throws
        -> (source: CGImageSource, kind: String, width: Int, height: Int, firstFrameOnly: Bool) {
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, noCache) else { throw PhotoImportError.unsupported }
        return try stillImage(source, edgeLimit: edgeLimit, pixelLimit: pixelLimit)
    }

    fileprivate static func stillImage(_ source: CGImageSource, edgeLimit: Int, pixelLimit: Int) throws
        -> (source: CGImageSource, kind: String, width: Int, height: Int, firstFrameOnly: Bool) {
        guard let kind = CGImageSourceGetType(source),
              [UTType.jpeg, .png, .heic, .heif, .gif, .webP].contains(where: { $0.identifier == kind as String }),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...edgeLimit).contains(width), (1...edgeLimit).contains(height), width * height <= pixelLimit
        else { throw PhotoImportError.unsupported }
        let animationFormat = [UTType.gif.identifier, UTType.webP.identifier].contains(kind as String)
        let frames = CGImageSourceGetCount(source)
        guard frames == 1 || (animationFormat && frames > 1),
              !animationFormat || (width <= 8192 && height <= 8192 && width * height <= 16_777_216)
        else { throw PhotoImportError.unsupported }
        return (source, kind as String, width, height, frames > 1)
    }

    fileprivate static func scaled(_ source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    fileprivate static func display(_ source: CGImageSource, original: DiskOutgoingFile? = nil,
                                    converted: Bool = false, firstFrameOnly: Bool = false) throws -> PickedPhoto {
        for (edge, quality) in [(2400, 0.89), (1800, 0.80), (1200, 0.73)] {
            try Task.checkCancellation()
            let picture: OutgoingPicture? = autoreleasepool {
                let data = NSMutableData()
                guard let image = scaled(source, edge: edge),
                      let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
                else { return nil }
                CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(target) else { return nil }
                return OutgoingPicture(jpeg: data as Data, original: original, convertedToJPEG: converted)
            }
            if let picture { return .init(picture: picture, firstFrameOnly: firstFrameOnly) }
        }
        throw PhotoImportError.unsupported
    }
}

/// The picker order is authoritative. A review may drop items but cannot
/// inject a different source or switch an item's quality.
struct ReviewedPictureBatch: Identifiable {
    static let limit = 10
    let id = UUID()
    let photos: [PickedPhoto]
    var original: Bool { photos.first?.picture.original != nil }

    init?(_ photos: [PickedPhoto]) {
        guard (1...Self.limit).contains(photos.count), Set(photos.map(\.id)).count == photos.count,
              let first = photos.first,
              photos.allSatisfy({ ($0.picture.original != nil) == (first.picture.original != nil) }) else { return nil }
        self.photos = photos
    }

    func keeping(_ selected: Set<UUID>) -> Self? {
        let matching = photos.filter { selected.contains($0.id) }
        guard selected.count == matching.count else { return nil }
        return .init(matching)
    }
}

struct PickedOriginalPhoto: Transferable {
    let photo: PickedPhoto

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            Self(photo: try importImage(received.file))
        }
    }

    static func importImage(_ url: URL) throws -> PickedPhoto {
        try importStagedImage(DiskOutgoingFile.stage(url, name: "photo.jpg", minimum: 1,
                                                   maximum: OutgoingPicture.maxOriginalBytes))
    }

    /// Use the same protected picker copy for byte checks and conversion.
    static func importStagedImage(_ sourceFile: DiskOutgoingFile) throws -> PickedPhoto {
        defer { withExtendedLifetime(sourceFile) {} }
        let limit = OutgoingPicture.maxOriginalBytes
        guard sourceFile.staging.ready, sourceFile.staging.name == "photo.jpg",
              sourceFile.staging.expectedBytes <= limit else { throw PhotoImportError.unsupported }
        let still = try PickedPhoto.stillImage(sourceFile.staging.url, edgeLimit: 8192, pixelLimit: 64_000_000)
        if still.kind == UTType.jpeg.identifier {
            return try PickedPhoto.display(still.source, original: sourceFile)
        }
        guard still.width * still.height <= 16_777_216,
              let image = PickedPhoto.scaled(still.source, edge: max(still.width, still.height)),
              (image.width == still.width && image.height == still.height) ||
              (image.width == still.height && image.height == still.width)
        else { throw PhotoImportError.unsupported }
        // Same protected temporary directory and cleanup as the staged input.
        let converted = sourceFile.staging.url.deletingLastPathComponent().appendingPathComponent("converted.jpg")
        defer { try? FileManager.default.removeItem(at: converted) }
        try Task.checkCancellation()
        guard let target = CGImageDestinationCreateWithURL(converted as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw PhotoImportError.unsupported }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw PhotoImportError.unsupported }
        let stagedJPEG = try DiskOutgoingFile.stage(converted, name: "photo.jpg", minimum: 1, maximum: limit)
        let jpeg = try PickedPhoto.stillImage(stagedJPEG.staging.url, edgeLimit: 8192, pixelLimit: 16_777_216)
        return try PickedPhoto.display(jpeg.source, original: stagedJPEG, converted: true,
                                       firstFrameOnly: still.firstFrameOnly)
    }
}
