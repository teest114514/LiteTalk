import AVFoundation
import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum VideoKind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case standard, original
    var id: Self { self }
    var title: String { self == .standard ? String(localized: "标准") : String(localized: "原始版本") }
    var mcpQuality: String { self == .standard ? "normal" : "original" }

    init?(mcpQuality: String) {
        switch mcpQuality {
        case "normal": self = .standard
        case "original": self = .original
        default: return nil
        }
    }

    func mcpFingerprint(_ identity: MCPFileIdentity) -> String {
        MCPFileIdentity.digest(Data(("xiaomei.mcp-video.v1\u{0}" + mcpQuality + "\u{0}" + identity.fingerprint).utf8))
    }
}

struct VideoCopy: Codable, Equatable {
    let kind: VideoKind
    let byteCount: UInt64

    func makeStaging(allowStandardRepresentation: Bool = false) throws -> AttachmentStaging {
        guard (1...AttachedVideo.maxReceiveBytes).contains(byteCount) else { throw FileChoiceError.tooLarge }
        let boundary: AttachmentStaging.Boundary = allowStandardRepresentation && kind == .standard
            ? .atMost(AttachedVideo.maxReceiveBytes) : .exact(byteCount)
        return try AttachmentStaging(name: "movie.part", boundary: boundary, readable: true)
    }
}

struct OriginalVideoSource: Codable, Equatable {
    let bytes: UInt64
    let sha256: String

    var isValid: Bool {
        (1...AttachedVideo.maxReceiveBytes).contains(bytes) && sha256.utf8.count == 64 &&
            sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct AttachedVideo: Codable, Equatable {
    static let maxReceiveBytes: UInt64 = 512 * 1024 * 1024
    let seconds: UInt32?
    let copies: [VideoCopy]
    let protectedPacket: Data?
    var originalSource: OriginalVideoSource? = nil

    var isValid: Bool {
        (seconds.map { (1...86_400).contains($0) } ?? true) &&
            copies.count <= 2 && Set(copies.map(\.kind)).count == copies.count &&
            copies.allSatisfy { (1...Self.maxReceiveBytes).contains($0.byteCount) } &&
            (originalSource.map { $0.isValid && copies.isEmpty && protectedPacket == nil } ?? true) &&
            (copies.isEmpty ? protectedPacket == nil :
                (protectedPacket.map { !$0.isEmpty && $0.count <= 24 * 1024 } ?? false))
    }

    func enriches(_ previous: AttachedVideo) -> Bool {
        isValid && originalSource == nil && previous.originalSource == nil &&
            copies.count > previous.copies.count && seconds == previous.seconds &&
            previous.copies.allSatisfy(copies.contains) &&
            (previous.protectedPacket.map { $0 == protectedPacket } ?? true)
    }

    var durationLabel: String? {
        guard let seconds else { return nil }
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct VideoFileReceipt: Decodable {
    enum Format: String, Decodable { case mp4, mov }
    let file: AttachmentReceipt
    let format: Format
}

/// A checked movie retains the private staging owner. Rename after format
/// inspection without copying bytes or making a second large allocation.
final class StagedVideo: Identifiable {
    let staging: AttachmentStaging
    let url: URL
    let byteCount: UInt64
    var id: UUID { staging.id }
    var ready: Bool { staging.ready(at: url, confirmedBytes: byteCount) }
    var asset: AVURLAsset { PrivateClip.localAsset(url) }

    convenience init(staging: AttachmentStaging, kind: VideoKind, format: VideoFileReceipt.Format) throws {
        try self.init(staging: staging, kind: kind, format: format, byteCount: staging.expectedBytes)
    }

    convenience init(staging: AttachmentStaging, kind: VideoKind, receipt: VideoFileReceipt) throws {
        guard receipt.file.isValid else { throw VideoChoiceError.unsupported }
        try self.init(staging: staging, kind: kind, format: receipt.format, byteCount: receipt.file.byteCount)
    }

    private init(staging: AttachmentStaging, kind: VideoKind, format: VideoFileReceipt.Format, byteCount: UInt64) throws {
        if kind == .original && staging.expectedBytes != byteCount { throw VideoChoiceError.unsupported }
        guard staging.name == "movie.part", staging.ready(at: staging.url, confirmedBytes: byteCount)
        else { throw VideoChoiceError.unsupported }
        let name = kind == .standard ? "视频" : "原始视频"
        let checked = staging.url.deletingLastPathComponent().appendingPathComponent(name + "." + format.rawValue)
        try FileManager.default.moveItem(at: staging.url, to: checked)
        guard staging.ready(at: checked, confirmedBytes: byteCount) else { throw VideoChoiceError.unsupported }
        self.staging = staging
        self.url = checked
        self.byteCount = byteCount
    }
}

enum VideoChoiceError: Error { case unsupported, tooLong, tooLarge, conversion }

struct OutgoingVideo: Sendable {
    static let maxBytes = 16 * 1024 * 1024
    static let maxSeconds: UInt32 = 120
    static let maxStandardSourceBytes: UInt64 = 256 * 1024 * 1024
    let movie: Data
    let poster: Data
    let seconds: UInt32
    let original: DiskOutgoingFile?
    // Source identity, not the bytes of an AVFoundation export (which can vary).
    let retryFingerprint: String?

    init(movie: Data, poster: Data, seconds: UInt32, original: DiskOutgoingFile? = nil) throws {
        try self.init(movie: movie, poster: poster, seconds: seconds, original: original, verifiedSource: original)
    }

    fileprivate init(movie: Data, poster: Data, seconds: UInt32, original: DiskOutgoingFile?,
                     verifiedSource: DiskOutgoingFile?) throws {
        guard movie.count > 12, movie.count <= Self.maxBytes,
              movie.dropFirst(4).starts(with: [0x66, 0x74, 0x79, 0x70]),
              (1...Self.maxSeconds).contains(seconds),
              poster.count >= 4, poster.count <= 192 * 1024,
              poster.starts(with: [0xff, 0xd8, 0xff]), poster.suffix(2) == Data([0xff, 0xd9]),
              original.map({ $0.staging.ready && OriginalVideoSource(bytes: $0.staging.expectedBytes,
                                                                      sha256: $0.sha256).isValid }) ?? true
        else { throw VideoChoiceError.unsupported }
        self.movie = movie
        self.poster = poster
        self.seconds = seconds
        self.original = original
        self.retryFingerprint = verifiedSource.map { input in
            let quality = original == nil ? "standard" : "original:" + input.staging.name
            return MCPFileIdentity.digest(Data("xiaomei.manual-video.v1:\(quality):\(input.staging.expectedBytes):\(input.sha256)".utf8))
        }
    }

    var summary: AttachedVideo {
        .init(seconds: seconds, copies: [], protectedPacket: nil, originalSource: original.map {
            .init(bytes: $0.staging.expectedBytes, sha256: $0.sha256)
        })
    }
}

struct FailedVideoRetry: Equatable {
    let key: MessageKey
    let original: TextDelivery
    let video: AttachedVideo
    let fingerprint: String

    func matches(_ selected: OutgoingVideo) -> Bool {
        selected.retryFingerprint == fingerprint && selected.summary == video && (selected.original?.staging.ready ?? true)
    }
}

struct VideoSubmission {
    let delivery: TextDelivery
    let video: OutgoingVideo
    let confirmedRecipient: String
}

struct MCPPreparedVideo: Sendable {
    let identity: MCPFileIdentity
    let quality: VideoKind
    let video: OutgoingVideo
    let playback: PrivateClip

    private init(identity: MCPFileIdentity, quality: VideoKind, video: OutgoingVideo, playback: PrivateClip) {
        self.identity = identity
        self.quality = quality
        self.video = video
        self.playback = playback
    }

    static func prepare(_ file: OutgoingFile, identity: MCPFileIdentity, quality: VideoKind) async throws -> Self {
        try Task.checkCancellation()
        let ext = (file.name as NSString).pathExtension.lowercased()
        guard ["mp4", "mov", "m4v", "3gp", "3g2"].contains(ext), file.bytes.count > 12,
              file.bytes.dropFirst(4).starts(with: [0x66, 0x74, 0x79, 0x70]), identity.matches(file)
        else { throw VideoChoiceError.unsupported }
        let staging = try AttachmentStaging(name: "original." + ext, boundary: .exact(UInt64(identity.count)), readable: true)
        try staging.writeVerifiedPayload(file.bytes, maximum: MCPFileIdentity.maximumBytes)
        let asset = PrivateClip.localAsset(staging.url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first,
              try await asset.load(.isPlayable) else { throw VideoChoiceError.unsupported }
        let size = try await track.load(.naturalSize)
        guard (1...4096).contains(size.width), (1...4096).contains(size.height),
              size.width * size.height <= 4096 * 2160 else { throw VideoChoiceError.unsupported }
        try Task.checkCancellation()
        let verified = DiskOutgoingFile(staging: staging, sha256: identity.sha256)
        // The existing picker enforces duration/output bounds and uses a
        // local AVURLAsset that forbids any external media references.
        let picked = try await PickedVideo.importStagedMovie(verified, original: quality == .original)
        try Task.checkCancellation()
        let playback = try PrivateClip()
        try playback.write(picked.payload.movie)
        return .init(identity: identity, quality: quality, video: picked.payload, playback: playback)
    }
}

@MainActor
protocol VideoSubmissionDriver {
    var account: String { get }
    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: VideoSubmissionDriver {
    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        return .simulated
    }
}

/// A Channels copy is bound to the original synced card's opaque evidence.
/// Swift never resolves the card's URLs or receives playback tickets.
struct ChannelsVideoSource: Equatable, Sendable {
    let account: String
    let key: MessageKey
    let packet: Data

    init?(account: String, key: MessageKey, card: LinkCard) {
        guard !account.isEmpty, !key.threadID.isEmpty, TextDelivery.validServerID(key.serverOrLocalID),
              card.kind == .channels, card.isValid, let packet = card.channelsPacket else { return nil }
        self.account = account
        self.key = key
        self.packet = packet
    }

    func matches(account: String, key: MessageKey, card: LinkCard?) -> Bool {
        card.flatMap { Self(account: account, key: key, card: $0) } == self
    }
}

/// Owns the same protected MP4 for playback and an explicitly approved copy
/// to Files. Rust verifies the download and container before returning a receipt.
final class StagedChannelsVideo: Identifiable, Sendable {
    private let source: ChannelsVideoSource
    let staging: AttachmentStaging
    let byteCount: UInt64
    var id: UUID { staging.id }
    var url: URL { staging.url }
    var ready: Bool { staging.ready(at: url, confirmedBytes: byteCount) }
    var asset: AVURLAsset { PrivateClip.localAsset(url) }

    private init(source: ChannelsVideoSource, staging: AttachmentStaging, byteCount: UInt64) {
        self.source = source
        self.staging = staging
        self.byteCount = byteCount
    }

    static func makeStaging() throws -> AttachmentStaging {
        try AttachmentStaging(name: "视频号视频.mp4", boundary: .atMost(UInt64(PrivateClip.channelsMaxBytes)), readable: true)
    }

    static func validate(_ file: AttachmentStaging, receipt: AttachmentReceipt,
                         source: ChannelsVideoSource) async throws -> Self {
        try Task.checkCancellation()
        guard receipt.isValid, receipt.byteCount <= UInt64(PrivateClip.channelsMaxBytes),
              file.name == "视频号视频.mp4", file.ready(at: file.url, confirmedBytes: receipt.byteCount)
        else { throw VideoChoiceError.unsupported }
        let result = Self(source: source, staging: file, byteCount: receipt.byteCount)
        let asset = result.asset
        guard try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw VideoChoiceError.unsupported }
        try Task.checkCancellation()
        guard result.ready else { throw VideoChoiceError.unsupported }
        return result
    }

    func canExport(account: String, key: MessageKey, card: LinkCard?) -> Bool {
        source.matches(account: account, key: key, card: card) && ready
    }
}

/// Movie files used by AVFoundation have random names in this app's temporary
/// directory. They are not shared or exported, and external media references
/// are disallowed even when the local container is otherwise valid.
final class PrivateClip: Sendable {
    static let channelsMaxBytes = 32 * 1024 * 1024
    private let directory: URL
    let url: URL

    init(movieExtension: String = "mp4") throws {
        #if os(iOS)
        LocalMediaStorage.captureAbandoned()
        #endif
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("xiaomei-video-" + UUID().uuidString,
                                                                                   isDirectory: true)
        url = directory.appendingPathComponent(movieExtension == "mov" ? "movie.mov" : "movie.mp4")
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: attributes)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func write(_ bytes: Data, maxBytes: Int = OutgoingVideo.maxBytes) throws {
        guard !bytes.isEmpty, bytes.count <= min(maxBytes, Self.channelsMaxBytes) else { throw VideoChoiceError.tooLarge }
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
    }

    static func localAsset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
    }

    var asset: AVURLAsset { Self.localAsset(url) }
}

/// The Photos picker supplies a temporary movie. Transcoding and reading the
/// compressed copy finish inside the transfer's lifetime.
struct PickedVideo: Transferable, Identifiable {
    let id = UUID()
    let payload: OutgoingVideo

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { incoming in
            try await importMovie(incoming.file)
        }
    }

    static func importMovie(_ url: URL, original: Bool = false) async throws -> PickedVideo {
        let ext = url.pathExtension.lowercased()
        let name = (original ? "original." : "source.") + (["mp4", "mov", "m4v", "3gp", "3g2"].contains(ext) ? ext : "mov")
        let limit = original ? AttachedVideo.maxReceiveBytes : OutgoingVideo.maxStandardSourceBytes
        let input = try DiskOutgoingFile.stage(url, name: name, minimum: 1, maximum: limit)
        return try await importStagedMovie(input, original: original)
    }

    // Hash and transcode the same protected picker copy, without re-opening
    // a provider path or duplicating an input that is already staged.
    static func importStagedMovie(_ input: DiskOutgoingFile, original: Bool = false) async throws -> PickedVideo {
        defer { withExtendedLifetime(input) {} }
        let limit = original ? AttachedVideo.maxReceiveBytes : OutgoingVideo.maxStandardSourceBytes
        guard input.staging.ready, (1...limit).contains(input.staging.expectedBytes)
        else { throw VideoChoiceError.tooLarge }
        let asset = PrivateClip.localAsset(input.staging.url)
        let sourceTime = try await asset.load(.duration).seconds
        guard sourceTime.isFinite, sourceTime > 0, sourceTime <= Double(OutgoingVideo.maxSeconds)
        else { throw VideoChoiceError.tooLong }
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset960x540),
              export.supportedFileTypes.contains(.mp4) else { throw VideoChoiceError.unsupported }
        try Task.checkCancellation()
        let temp = try PrivateClip()
        export.metadata = []
        export.metadataItemFilter = AVMetadataItemFilter.forSharing()
        export.shouldOptimizeForNetworkUse = true
        export.fileLengthLimit = Int64(OutgoingVideo.maxBytes)
        try await exportMovie(export, to: temp.url)
        try Task.checkCancellation()
        let output = temp.asset
        let playbackTime = try await output.load(.duration).seconds
        guard playbackTime.isFinite, playbackTime > 0, abs(playbackTime - sourceTime) < 0.35
        else { throw VideoChoiceError.conversion }
        let clip = try OutgoingFile.read(temp.url).bytes
        let generator = AVAssetImageGenerator(asset: output)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        let frame = try await generator.image(at: .zero).image
        try Task.checkCancellation()
        let jpg = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpg, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw VideoChoiceError.conversion }
        CGImageDestinationAddImage(dest, frame, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw VideoChoiceError.conversion }
        let seconds = UInt32(max(1, min(Double(OutgoingVideo.maxSeconds), playbackTime.rounded(.up))))
        return .init(payload: try .init(movie: clip, poster: jpg as Data, seconds: seconds,
                                        original: original ? input : nil, verifiedSource: input))
    }

    private static func exportMovie(_ export: AVAssetExportSession, to url: URL) async throws {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            try await export.export(to: url, as: .mp4)
        } else {
            try await exportMovieLegacy(export, to: url)
        }
        #else
        guard #available(macOS 15.0, *) else { throw VideoChoiceError.unsupported }
        try await export.export(to: url, as: .mp4)
        #endif
    }

    #if os(iOS)
    @available(iOS, introduced: 17.0, obsoleted: 18.0)
    private static func exportMovieLegacy(_ export: AVAssetExportSession, to url: URL) async throws {
        export.outputURL = url
        export.outputFileType = .mp4
        await withTaskCancellationHandler {
            await export.export()
        } onCancel: {
            export.cancelExport()
        }
        guard export.status == .completed else { throw export.error ?? VideoChoiceError.conversion }
    }
    #endif
}

/// Originals stay in protected staging; only the bounded playback copies
/// and thumbnails are held in memory. A batch has exactly one quality mode.
struct ReviewedVideoBatch: Identifiable {
    static let limit = 10
    static let playbackLimit: UInt64 = 64 * 1024 * 1024
    static let originalLimit = AttachedVideo.maxReceiveBytes

    let id = UUID()
    let videos: [PickedVideo]
    let original: Bool
    let playbackBytes: UInt64
    let originalBytes: UInt64

    init?(_ videos: [PickedVideo]) {
        guard (1...Self.limit).contains(videos.count), Set(videos.map(\.id)).count == videos.count,
              let first = videos.first else { return nil }
        let original = first.payload.original != nil
        var playbackBytes: UInt64 = 0, originalBytes: UInt64 = 0
        for item in videos {
            let payload = item.payload
            let size = UInt64(payload.movie.count + payload.poster.count)
            guard (payload.original != nil) == original, payload.summary.isValid,
                  size <= Self.playbackLimit - playbackBytes else { return nil }
            playbackBytes += size
            if let source = payload.original {
                let bytes = source.staging.expectedBytes
                guard source.staging.ready, bytes <= Self.originalLimit - originalBytes else { return nil }
                originalBytes += bytes
            }
        }
        self.videos = videos
        self.original = original
        self.playbackBytes = playbackBytes
        self.originalBytes = originalBytes
    }

    func reviewing(_ order: [UUID]) -> Self? {
        let choices = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })
        let selected = order.compactMap { choices[$0] }
        guard selected.count == order.count else { return nil }
        return Self(selected)
    }
}

/// Stage the provider's current representation unchanged before the picker
/// releases its temporary URL. AVFoundation transcodes only the playback copy.
struct PickedOriginalVideo: Transferable {
    let selection: PickedVideo

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { incoming in
            try await prepare(incoming.file)
        }
    }

    static func prepare(_ url: URL) async throws -> Self {
        return .init(selection: try await PickedVideo.importMovie(url, original: true))
    }
}
