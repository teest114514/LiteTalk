import CryptoKit
import Foundation
import Darwin
import UniformTypeIdentifiers

struct AttachedFile: Codable, Equatable {
    static let maxDownloadBytes: UInt64 = 512 * 1024 * 1024
    let name: String
    let byteCount: UInt64?
    let protectedPacket: Data?
    var sourceSHA256: String? = nil
    var uploading: Bool? = nil

    var isValid: Bool {
        Self.validName(name) && (byteCount.map { $0 > 0 } ?? true) &&
            (sourceSHA256.map { protectedPacket == nil && (byteCount ?? 0) > UInt64(OutgoingFile.maxBytes)
                && (byteCount ?? 0) <= Self.maxDownloadBytes && Self.validDigest($0) } ?? true) &&
            (protectedPacket.map {
                !$0.isEmpty && $0.count <= 24 * 1024 && (byteCount ?? 0) > 0 &&
                    (byteCount ?? 0) <= Self.maxDownloadBytes
            } ?? true)
    }

    var sizeLabel: String? {
        guard let byteCount, let length = Int64(exactly: byteCount) else { return nil }
        return ByteCountFormatter.string(fromByteCount: length, countStyle: .file)
    }

    static func validDigest(_ sha: String) -> Bool {
        sha.utf8.count == 64 && sha.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value != "." && value != ".." &&
            value.trimmingCharacters(in: .whitespacesAndNewlines) == value &&
            !value.contains("/") && !value.contains("\\") && !value.contains(":") &&
            value.unicodeScalars.allSatisfy { scalar in
                !CharacterSet.controlCharacters.contains(scalar) &&
                    ![0x061c, 0x200e, 0x200f].contains(scalar.value) &&
                    !(0x202a...0x202e).contains(scalar.value) &&
                    !(0x2066...0x2069).contains(scalar.value)
            }
    }
}

enum FileChoiceError: Error { case invalidName, tooLarge, notRegular, changed }

/// Holds only an explicitly selected file in memory. Never follows a bookmark
/// after the picker returns, uploads a directory, or retains a staging copy.
struct OutgoingFile: Sendable, Identifiable {
    static let maxBytes = 16 * 1024 * 1024
    let id = UUID()
    let name: String
    let bytes: Data
    let sha256: String

    var summary: AttachedFile { .init(name: name, byteCount: UInt64(bytes.count), protectedPacket: nil) }

    init(name: String, bytes: Data) throws {
        guard AttachedFile.validName(name) else { throw FileChoiceError.invalidName }
        guard (1...Self.maxBytes).contains(bytes.count) else { throw FileChoiceError.tooLarge }
        self.name = name
        self.bytes = bytes
        sha256 = MCPFileIdentity.digest(bytes)
    }

    static func read(_ url: URL, limit: Int = maxBytes) throws -> OutgoingFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        guard AttachedFile.validName(name) else { throw FileChoiceError.invalidName }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FileChoiceError.notRegular }
        guard let size = values.fileSize, (1...max(1, min(maxBytes, limit))).contains(size) else { throw FileChoiceError.tooLarge }
        // Open the same picker URL without following a replacement symlink.
        // Nonblocking open also avoids hanging if a provider swaps in a FIFO.
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw FileChoiceError.notRegular }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_size == Int64(size) else { throw FileChoiceError.changed }
        var data = Data()
        data.reserveCapacity(size)
        while data.count <= size {
            try Task.checkCancellation()
            let want = min(size - data.count + 1, 256 * 1024)
            guard let batch = try handle.read(upToCount: want), !batch.isEmpty else { break }
            data.append(batch)
        }
        var after = stat()
        guard data.count == size, fstat(fd, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        else { throw FileChoiceError.changed }
        return try .init(name: name, bytes: data)
    }
}

struct FileSubmission {
    let delivery: TextDelivery
    let file: OutgoingFile
    let confirmedRecipient: String
}

struct MCPFileIdentity: Equatable, Sendable {
    static let maximumBytes = 4 * 1024 * 1024
    let name: String
    let count: Int
    let sha256: String

    init?(name: String, count: Int, sha256: String) {
        guard AttachedFile.validName(name), (1...Self.maximumBytes).contains(count), AttachedFile.validDigest(sha256)
        else { return nil }
        self.name = name
        self.count = count
        self.sha256 = sha256
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    var fingerprint: String {
        Self.digest(Data(("xiaomei.mcp-file.v1\u{0}" + name + "\u{0}" + String(count) + "\u{0}" + sha256).utf8))
    }

    func matches(_ file: OutgoingFile) -> Bool {
        file.name == name && file.bytes.count == count && file.sha256 == sha256
    }
}

@MainActor
protocol FileSubmissionDriver {
    var account: String { get }
    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: FileSubmissionDriver {
    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        return .simulated
    }
}

struct AttachmentReceipt: Decodable, Sendable {
    let byteCount: UInt64
    let sha256: String

    var isValid: Bool {
        (1...AttachedFile.maxDownloadBytes).contains(byteCount) &&
            sha256.utf8.count == 64 && sha256.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
    }
}

/// Owns an empty, private, uniquely named file for one transfer. The native
/// worker retains it while writing; the view can cancel and drop its copy.
final class AttachmentStaging: @unchecked Sendable, Identifiable {
    enum Boundary: Equatable, Sendable {
        case exact(UInt64)
        case atMost(UInt64)

        var limit: UInt64 {
            switch self { case .exact(let n), .atMost(let n): n }
        }
    }

    let id = UUID()
    let url: URL
    let name: String
    let boundary: Boundary
    var expectedBytes: UInt64 {
        if case .exact(let count) = boundary { return count }
        return 0
    }
    // Set only by the authenticated download path, after the receipt has passed.
    @MainActor var keepableOriginal: AccountMediaCache.VerifiedOriginal?
    let descriptor: Int32
    private let directory: URL

    #if os(iOS)
    private static let removedAbandonedDownloads: Void = {
        // This runs before the first private file of this process is created.
        // Never sweep other temporary files or user-exported copies.
        let manager = FileManager.default
        let prefix = "xiaomei-attachment-"
        let entries = (try? manager.contentsOfDirectory(at: manager.temporaryDirectory,
                          includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        for item in entries {
            let name = item.lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let info = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true else { continue }
            try? manager.removeItem(at: item)
        }
    }()
    #endif

    convenience init(file: AttachedFile, readable: Bool = false) throws {
        guard let count = file.byteCount else { throw FileChoiceError.tooLarge }
        try self.init(name: file.name, boundary: .exact(count), readable: readable)
    }

    init(name: String, boundary: Boundary, readable: Bool) throws {
        #if os(iOS)
        LocalMediaStorage.captureAbandoned()
        _ = Self.removedAbandonedDownloads
        #endif
        guard AttachedFile.validName(name), (1...AttachedFile.maxDownloadBytes).contains(boundary.limit) else {
            throw FileChoiceError.tooLarge
        }
        self.boundary = boundary
        self.name = name
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("xiaomei-attachment-" + id.uuidString, isDirectory: true)
        directory = folder
        let destination = folder.appendingPathComponent(name, isDirectory: false)
        url = destination
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: attributes)
        let fd = destination.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            let access = readable ? O_RDWR : O_WRONLY
            return Darwin.open(path, access | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: folder)
            throw FileChoiceError.notRegular
        }
        #if os(iOS)
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        } catch {
            _ = Darwin.close(fd)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        #endif
        descriptor = fd
    }

    deinit {
        _ = Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: directory)
    }

    var currentBytes: UInt64 {
        var info = stat()
        guard fstat(descriptor, &info) == 0, let size = UInt64(exactly: info.st_size) else { return 0 }
        return size
    }

    func matches(_ receipt: AttachmentReceipt) -> Bool {
        receipt.isValid && receipt.byteCount == expectedBytes && ready
    }

    var ready: Bool { ready(at: url) }

    func ready(at candidate: URL) -> Bool {
        expectedBytes > 0 && ready(at: candidate, confirmedBytes: expectedBytes)
    }

    /// A bounded staging file must never be exposed using only its current
    /// size. The caller supplies the successful, verified transport length.
    func ready(at candidate: URL, confirmedBytes: UInt64) -> Bool {
        switch boundary {
        case .exact(let count):
            guard confirmedBytes == count else { return false }
        case .atMost(let limit):
            guard (1...limit).contains(confirmedBytes) else { return false }
        }
        guard candidate.isFileURL, candidate.deletingLastPathComponent() == directory else { return false }
        var original = stat()
        var target = stat()
        guard fstat(descriptor, &original) == 0,
              candidate.withUnsafeFileSystemRepresentation({ path in
                  guard let path else { return Int32(-1) }
                  return lstat(path, &target)
              }) == 0,
              (target.st_mode & S_IFMT) == S_IFREG && target.st_nlink == 1,
              target.st_ino == original.st_ino && target.st_dev == original.st_dev,
              UInt64(exactly: original.st_size) == confirmedBytes,
              UInt64(exactly: target.st_size) == confirmedBytes else { return false }
        return true
    }

    /// Read a small verified staging copy without returning its private path.
    func readBoundedCopy(at candidate: URL, confirmedBytes: UInt64, maximum: Int) throws -> Data {
        guard maximum > 0, maximum < Int.max, (1...UInt64(maximum)).contains(confirmedBytes),
              ready(at: candidate, confirmedBytes: confirmedBytes) else { throw FileChoiceError.changed }
        let fd = candidate.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw FileChoiceError.notRegular }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var original = stat(), before = stat(), after = stat()
        guard fstat(descriptor, &original) == 0, fstat(fd, &before) == 0,
              before.st_ino == original.st_ino, before.st_dev == original.st_dev,
              (before.st_mode & S_IFMT) == S_IFREG, before.st_nlink == 1,
              before.st_size == Int64(confirmedBytes) else { throw FileChoiceError.changed }
        guard let data = try handle.read(upToCount: Int(confirmedBytes) + 1), data.count == Int(confirmedBytes),
              fstat(fd, &after) == 0, before.st_size == after.st_size, after.st_nlink == 1,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              ready(at: candidate, confirmedBytes: confirmedBytes) else { throw FileChoiceError.changed }
        return data
    }

    func openSendHandles() throws -> AttachmentSendHandles {
        guard ready else { throw FileChoiceError.changed }
        let source = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard source >= 0 else { throw FileChoiceError.notRegular }
        var original = stat()
        var current = stat()
        guard fstat(descriptor, &original) == 0, fstat(source, &current) == 0,
              current.st_ino == original.st_ino && current.st_dev == original.st_dev,
              (current.st_mode & S_IFMT) == S_IFREG && current.st_nlink == 1,
              UInt64(exactly: current.st_size) == expectedBytes else {
            _ = Darwin.close(source)
            throw FileChoiceError.changed
        }
        let journalURL = directory.appendingPathComponent(".xiaomei-transfer-" + UUID().uuidString)
        let journal = journalURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard journal >= 0 else {
            _ = Darwin.close(source)
            throw FileChoiceError.notRegular
        }
        let handles = AttachmentSendHandles(source: source, journal: journal, journalURL: journalURL)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: journalURL.path)
        #endif
        return handles
    }

    func writeDemo(_ data: Data) throws {
        try writeVerifiedPayload(data, maximum: OutgoingFile.maxBytes)
    }

    /// For narrow callers that already verified a complete in-memory
    /// response. This only checks staging boundaries, not network evidence.
    func writeVerifiedPayload(_ data: Data, maximum: Int) throws {
        guard expectedBytes > 0, data.count <= maximum, UInt64(data.count) == expectedBytes, currentBytes == 0
        else { throw FileChoiceError.changed }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try output.write(contentsOf: data)
        try output.synchronize()
        guard ready else { throw FileChoiceError.changed }
    }
}


struct VerifiedStagedCopy: Identifiable, Sendable {
    let staging: AttachmentStaging
    let url: URL
    let bytes: UInt64
    var id: UUID { staging.id }
    var ready: Bool { staging.ready(at: url, confirmedBytes: bytes) }

    /// Stage bytes already verified by the native media path. The unique
    /// file remains private until the caller explicitly opens Files export.
    static func stage(_ data: Data, name: String, maximum: Int) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let bytes = UInt64(data.count)
            let staging = try AttachmentStaging(name: name, boundary: .exact(bytes), readable: false)
            try staging.writeVerifiedPayload(data, maximum: maximum)
            try Task.checkCancellation()
            return Self(staging: staging, url: staging.url, bytes: bytes)
        }
        let copy = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        return copy
    }
}

final class AttachmentSendHandles {
    let source: Int32
    let journal: Int32
    private let journalURL: URL

    init(source: Int32, journal: Int32, journalURL: URL) {
        self.source = source; self.journal = journal; self.journalURL = journalURL
    }

    deinit {
        _ = Darwin.close(source)
        _ = Darwin.close(journal)
        try? FileManager.default.removeItem(at: journalURL)
    }
}

/// One selected, privately staged disk file. Provider access ends before review;
/// the outbox records only metadata and the hash of the reviewed version.
struct DiskOutgoingFile: Sendable, Identifiable {
    let staging: AttachmentStaging
    let sha256: String
    var id: UUID { staging.id }
    var summary: AttachedFile {
        .init(name: staging.name, byteCount: staging.expectedBytes, protectedPacket: nil, sourceSHA256: sha256)
    }

    static func read(_ url: URL) throws -> Self {
        try stage(url, name: url.lastPathComponent, minimum: UInt64(OutgoingFile.maxBytes) + 1)
    }

    static func stage(_ url: URL, name: String, minimum: UInt64,
                      maximum: UInt64 = AttachedFile.maxDownloadBytes,
                      reserve: ((UInt64) -> Bool)? = nil, cancelled: () -> Bool = { false }) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard AttachedFile.validName(name) else { throw FileChoiceError.invalidName }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw FileChoiceError.notRegular }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? source.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG else {
            throw FileChoiceError.notRegular
        }
        guard let length = UInt64(exactly: before.st_size), length >= minimum, length > 0,
              length <= maximum, length <= AttachedFile.maxDownloadBytes,
              reserve?(length) != false else { throw FileChoiceError.tooLarge }
        let staging = try AttachmentStaging(file: .init(name: name, byteCount: length, protectedPacket: nil))
        let output = FileHandle(fileDescriptor: staging.descriptor, closeOnDealloc: false)
        var sha = SHA256()
        var copied: UInt64 = 0
        while copied < length {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let want = Int(min(length - copied, 512 * 1024))
            copied += try autoreleasepool { () throws -> UInt64 in
                guard let chunk = try source.read(upToCount: want), !chunk.isEmpty else {
                    throw FileChoiceError.changed
                }
                try output.write(contentsOf: chunk)
                sha.update(data: chunk)
                return UInt64(chunk.count)
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size, before.st_ino == after.st_ino,
              before.st_dev == after.st_dev, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              staging.ready else { throw FileChoiceError.changed }
        try output.synchronize()
        try Task.checkCancellation()
        return .init(staging: staging, sha256: sha.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

enum PickedOutgoingFile: Sendable, Identifiable {
    case ordinary(OutgoingFile), disk(DiskOutgoingFile)

    var id: UUID {
        switch self { case .ordinary(let item): item.id; case .disk(let item): item.id }
    }

    var summary: AttachedFile {
        switch self { case .ordinary(let item): item.summary; case .disk(let item): item.summary }
    }

    var sha256: String {
        switch self { case .ordinary(let file): file.sha256; case .disk(let file): file.sha256 }
    }

    var ready: Bool {
        switch self {
        case .ordinary: return summary.isValid
        case .disk(let file): return file.staging.ready && file.summary.isValid
        }
    }

    static func read(_ url: URL, allowDisk: Bool,
                     remainingTotal: UInt64 = AttachedFile.maxDownloadBytes,
                     remainingMemory: UInt64 = UInt64(OutgoingFile.maxBytes)) throws -> Self {
        guard url.isFileURL else { throw FileChoiceError.notRegular }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
              let size = metadata.fileSize, let length = UInt64(exactly: size) else { throw FileChoiceError.notRegular }
        guard length > 0, length <= remainingTotal else { throw FileChoiceError.tooLarge }
        if length > UInt64(OutgoingFile.maxBytes) {
            guard allowDisk else { throw FileChoiceError.tooLarge }
            return .disk(try DiskOutgoingFile.stage(url, name: url.lastPathComponent,
                         minimum: UInt64(OutgoingFile.maxBytes) + 1, maximum: remainingTotal))
        }
        let limit = min(remainingMemory, remainingTotal, UInt64(OutgoingFile.maxBytes))
        guard length <= limit else { throw FileChoiceError.tooLarge }
        return .ordinary(try OutgoingFile.read(url, limit: Int(limit)))
    }
}

struct FailedFileRetry: Equatable, Identifiable {
    var id: MessageKey { key }
    let key: MessageKey
    let original: TextDelivery
    let file: AttachedFile
    let sha256: String

    func matches(_ selected: PickedOutgoingFile) -> Bool {
        selected.ready && selected.summary == file && selected.sha256 == sha256
    }

    @MainActor
    func prepare(_ url: URL) async throws -> PickedOutgoingFile {
        let name = file.name
        guard let length = file.byteCount, url.lastPathComponent == name else { throw FileChoiceError.changed }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try PickedOutgoingFile.read(url, allowDisk: length > UInt64(OutgoingFile.maxBytes), remainingTotal: length)
        }
        let selected = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard matches(selected) else { throw FileChoiceError.changed }
        return selected
    }
}

/// All selected files are prepared before review. No provider URLs or payloads
/// are persisted or reopened after the picker-granted import finishes.
struct ReviewedFileBatch: Identifiable, Sendable {
    static let limit = 10
    static let totalLimit = AttachedFile.maxDownloadBytes
    static let memoryLimit: UInt64 = 64 * 1024 * 1024

    let id = UUID()
    let files: [PickedOutgoingFile]
    let byteCount: UInt64

    enum Issue: Error { case invalidSelection, item(Int) }

    init?(_ files: [PickedOutgoingFile]) {
        guard (1...Self.limit).contains(files.count), Set(files.map(\.id)).count == files.count,
              files.allSatisfy(\.ready) else { return nil }
        var total: UInt64 = 0, memory: UInt64 = 0
        for file in files {
            guard let bytes = file.summary.byteCount, bytes <= Self.totalLimit - total else { return nil }
            total += bytes
            if case .ordinary = file {
                guard bytes <= Self.memoryLimit - memory else { return nil }
                memory += bytes
            }
        }
        self.files = files
        byteCount = total
    }

    static func read(_ urls: [URL], allowDisk: Bool) throws -> Self {
        guard (1...Self.limit).contains(urls.count),
              Set(urls.map(\.standardizedFileURL)).count == urls.count else { throw Issue.invalidSelection }
        var remainingTotal = Self.totalLimit, remainingMemory = Self.memoryLimit
        var files: [PickedOutgoingFile] = []
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            do {
                let file = try PickedOutgoingFile.read(url, allowDisk: allowDisk,
                                                       remainingTotal: remainingTotal, remainingMemory: remainingMemory)
                guard let bytes = file.summary.byteCount, bytes <= remainingTotal else { throw FileChoiceError.tooLarge }
                remainingTotal -= bytes
                if case .ordinary = file {
                    guard bytes <= remainingMemory else { throw FileChoiceError.tooLarge }
                    remainingMemory -= bytes
                }
                files.append(file)
            } catch is CancellationError { throw CancellationError() }
            catch { throw Issue.item(index + 1) }
        }
        guard let result = Self(files) else { throw Issue.invalidSelection }
        return result
    }

    func reviewing(_ order: [UUID]) -> Self? {
        let sources = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        let scoped = order.compactMap { sources[$0] }
        guard scoped.count == order.count else { return nil }
        return .init(scoped)
    }
}

enum StagedConversationAttachment: Identifiable, Sendable {
    case picture(PickedPhoto), file(PickedOutgoingFile), video(PickedVideo)

    var id: UUID {
        switch self {
        case .picture(let item): item.id
        case .file(let item): item.id
        case .video(let item): item.id
        }
    }

    var memoryBytes: UInt64 {
        switch self {
        case .picture(let item): UInt64(item.picture.jpeg.count)
        case .file(.ordinary(let file)): UInt64(file.bytes.count)
        case .file(.disk): 0
        case .video(let item): UInt64(item.payload.movie.count + item.payload.poster.count)
        }
    }

    var stagedBytes: UInt64 {
        switch self {
        case .picture(let item): item.picture.original?.staging.expectedBytes ?? 0
        case .file(.disk(let file)): file.staging.expectedBytes
        case .file(.ordinary): 0
        case .video(let item): item.payload.original?.staging.expectedBytes ?? 0
        }
    }

    var ready: Bool {
        switch self {
        case .picture(let item): item.picture.original?.staging.ready != false
        case .file(let file): file.ready
        case .video(let item):
            item.payload.summary.isValid && item.payload.original?.staging.ready != false
        }
    }
}

/// One Files selection can produce a mixed composer draft. Conversion is
/// local and never changes the recipient or admits a partial selection.
enum ConversationFileImport {
    enum Mode: Sendable { case automatic, originalMedia, originalFiles }
    enum Kind: Equatable, Sendable {
        case picture, video, file

        var label: String {
            switch self {
            case .picture: "图片"
            case .video: "视频"
            case .file: "文件"
            }
        }
    }
    enum Issue: Error, Equatable { case invalidSelection, item(Int, Kind) }

    private static let photos: Set<UTType> = [.jpeg, .png, .heic, .heif, .gif, .webP]
    private static let movieExtensions = ["mp4", "mov", "m4v", "3gp", "3g2", "mj2"]
    private static let movies = Set(movieExtensions.compactMap { UTType(filenameExtension: $0) }.filter { !$0.isDynamic })
    private static let pictureExtensions = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"]

    static func kind(contentType: UTType?, pathExtension: String) -> Kind {
        if let contentType {
            if photos.contains(contentType) { return .picture }
            if movies.contains(contentType) { return .video }
            // A specific reported type takes priority over the filename.
            if contentType != .data && contentType != .item && contentType != .content &&
                contentType != .image && contentType != .movie && !contentType.isDynamic {
                return .file
            }
        }
        let ext = pathExtension.lowercased()
        if contentType != .movie && pictureExtensions.contains(ext) { return .picture }
        if contentType != .image && movieExtensions.contains(ext) { return .video }
        return .file
    }

    private static func kind(of url: URL) -> Kind {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        return kind(contentType: contentType, pathExtension: url.pathExtension)
    }

    static func read(_ urls: [URL], mode: Mode, allowDisk: Bool) async throws -> [StagedConversationAttachment] {
        guard (1...ConversationAttachmentDraft.limit).contains(urls.count),
              urls.allSatisfy(\.isFileURL),
              Set(urls.map(\.standardizedFileURL)).count == urls.count else { throw Issue.invalidSelection }
        let originalQuality = mode == .originalMedia
        guard !originalQuality || allowDisk else { throw Issue.invalidSelection }
        var remainingSource = ReviewedFileBatch.totalLimit
        var remainingMemory = ReviewedFileBatch.memoryLimit
        var remainingStaged = ReviewedFileBatch.totalLimit
        var items: [StagedConversationAttachment] = []
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            let type = mode == .originalFiles ? .file : kind(of: url)
            do {
                let item: StagedConversationAttachment
                let sourceBytes: UInt64
                switch type {
                case .picture:
                    let bound = originalQuality ? min(remainingStaged, OutgoingPicture.maxOriginalBytes) : 50 * 1024 * 1024
                    let source = try DiskOutgoingFile.stage(url, name: originalQuality ? "photo.jpg" : "source.image",
                                                            minimum: 1, maximum: min(remainingSource, bound))
                    defer { withExtendedLifetime(source) {} }
                    item = .picture(try originalQuality
                        ? PickedOriginalPhoto.importStagedImage(source)
                        : PickedPhoto.importImage(source.staging.url))
                    sourceBytes = source.staging.expectedBytes
                case .video:
                    let ext = url.pathExtension.lowercased()
                    let filename = (originalQuality ? "original." : "source.") + (movieExtensions.contains(ext) ? ext : "mov")
                    let bound = originalQuality ? min(remainingStaged, AttachedVideo.maxReceiveBytes) : OutgoingVideo.maxStandardSourceBytes
                    let source = try DiskOutgoingFile.stage(url, name: filename, minimum: 1,
                                                            maximum: min(remainingSource, bound))
                    defer { withExtendedLifetime(source) {} }
                    item = .video(try await PickedVideo.importStagedMovie(source, original: originalQuality))
                    sourceBytes = source.staging.expectedBytes
                case .file:
                    let file = try PickedOutgoingFile.read(url, allowDisk: allowDisk,
                                                           remainingTotal: min(remainingSource, remainingStaged),
                                                           remainingMemory: remainingMemory)
                    guard let bytes = file.summary.byteCount else { throw FileChoiceError.changed }
                    item = .file(file)
                    sourceBytes = bytes
                }
                try Task.checkCancellation()
                guard sourceBytes <= remainingSource, item.memoryBytes <= remainingMemory,
                      item.stagedBytes <= remainingStaged, item.ready
                else { throw FileChoiceError.tooLarge }
                remainingSource -= sourceBytes
                remainingMemory -= item.memoryBytes
                remainingStaged -= item.stagedBytes
                items.append(item)
            } catch is CancellationError { throw CancellationError() }
            catch { throw Issue.item(index + 1, type) }
        }
        guard ConversationAttachmentDraft(items) != nil else { throw Issue.invalidSelection }
        return items
    }
}

/// Begins system item-provider loads synchronously in the paste/drop callback.
/// The provider's temporary URL dies with its callback, so take ownership of
/// the bytes there, under a shared budget, before doing any async conversion.
final class ProviderAttachmentBatch: Sendable {
    private static let documentTypes: [UTType] = [.pdf, .archive, .spreadsheet, .presentation, .rtf]
    static let contentTypes: [UTType] = [.image, .movie] + documentTypes
    private typealias Kind = ConversationFileImport.Kind

    private struct Source: Sendable {
        let index: Int
        let kind: Kind
        let file: DiskOutgoingFile
    }

    private final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining = ReviewedFileBatch.totalLimit
        private var stopped = false
        private var revoked = false

        var cancelled: Bool { lock.withLock { stopped } }
        var explicitlyCancelled: Bool { lock.withLock { revoked } }
        func stop() { lock.withLock { stopped = true } }
        func cancel() { lock.withLock { stopped = true; revoked = true } }
        func reserve(_ bytes: UInt64) -> Bool {
            lock.withLock {
                guard !stopped, bytes <= remaining else { return false }
                remaining -= bytes
                return true
            }
        }
    }

    private let stream: AsyncThrowingStream<Source, Error>
    private let continuation: AsyncThrowingStream<Source, Error>.Continuation
    private let budget: Budget
    private let transfers: [Progress]
    private let count: Int
    private let allowDisk: Bool

    init(_ providers: [NSItemProvider], allowDisk: Bool) throws {
        let plans = providers.compactMap(Self.plan)
        guard (1...ConversationAttachmentDraft.limit).contains(providers.count),
              plans.count == providers.count else { throw ConversationFileImport.Issue.invalidSelection }
        let channel = AsyncThrowingStream<Source, Error>.makeStream()
        let budget = Budget()
        self.stream = channel.stream
        self.continuation = channel.continuation
        self.count = plans.count
        self.budget = budget
        self.allowDisk = allowDisk

        var pending: [Progress] = []
        for (index, provider) in providers.enumerated() {
            let type = plans[index]
            let name = provider.suggestedName
            let receive: @Sendable (URL?) -> Void = { url in
                guard !budget.cancelled else { return }
                let kind = Self.kind(for: type)
                do {
                    guard let url, url.isFileURL, url.host?.isEmpty != false else { throw FileChoiceError.notRegular }
                    let maximum: UInt64
                    switch kind {
                    case .picture: maximum = 50 * 1024 * 1024
                    case .video: maximum = 256 * 1024 * 1024
                    case .file: maximum = allowDisk ? ReviewedFileBatch.totalLimit : UInt64(OutgoingFile.maxBytes)
                    }
                    let filename = Self.filename(url: url, type: type, name: name, kind: kind)
                    let copy = try DiskOutgoingFile.stage(url, name: filename, minimum: 1, maximum: maximum,
                                                          reserve: budget.reserve, cancelled: { budget.cancelled })
                    if !budget.cancelled { channel.continuation.yield(.init(index: index, kind: kind, file: copy)) }
                } catch {
                    if !budget.cancelled {
                        channel.continuation.finish(throwing: ConversationFileImport.Issue.item(index + 1, kind))
                        budget.stop()
                    }
                }
            }
            // Only request actual file representations. A provider that gives
            // us a bare URL string or serialized path is not a file grant.
            pending.append(provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                receive(error == nil ? url : nil)
            })
        }
        self.transfers = pending
    }

    private static func plan(_ provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        return types.first(where: {
            ConversationFileImport.kind(contentType: $0, pathExtension: "") != .file
        }) ?? types.first(where: { offered in
            offered == .image || offered == .movie || documentTypes.contains(where: offered.conforms(to:))
        })
    }

    private static func kind(for type: UTType) -> Kind {
        if type == .image { return .picture }
        if type == .movie { return .video }
        return ConversationFileImport.kind(contentType: type, pathExtension: "")
    }

    private static func filename(url: URL, type: UTType, name: String?, kind: Kind) -> String {
        switch kind {
        case .picture: return "source.image"
        case .video:
            let ext = type.preferredFilenameExtension ?? url.pathExtension
            return "source." + (["mov", "mp4", "m4v", "3gp", "3g2", "mj2"].contains(ext.lowercased()) ? ext : "mov")
        case .file:
            let supplied = name ?? url.lastPathComponent
            let ext = type.preferredFilenameExtension
            let adjusted = URL(fileURLWithPath: supplied).pathExtension.isEmpty && ext != nil
                ? supplied + "." + (ext ?? "") : supplied
            return AttachedFile.validName(adjusted) ? adjusted : "附件"
        }
    }

    deinit { cancel() }

    func cancel() {
        budget.cancel()
        continuation.finish(throwing: CancellationError())
        for transfer in transfers { transfer.cancel() }
    }

    func read() async throws -> [StagedConversationAttachment] {
        try await withTaskCancellationHandler {
            defer { cancel() }
            if budget.explicitlyCancelled { throw CancellationError() }
            var sources: [Int: Source] = [:]
            for try await source in stream {
                try Task.checkCancellation()
                sources[source.index] = source
                if sources.count == count { break }
            }
            guard sources.count == count else { throw ConversationFileImport.Issue.invalidSelection }
            var items: [StagedConversationAttachment] = []
            var memory = ReviewedFileBatch.memoryLimit
            for index in 0..<count {
                try Task.checkCancellation()
                if budget.explicitlyCancelled { throw CancellationError() }
                guard let source = sources.removeValue(forKey: index) else { throw ConversationFileImport.Issue.invalidSelection }
                defer { withExtendedLifetime(source.file) {} }
                do {
                    let item: StagedConversationAttachment
                    switch source.kind {
                    case .picture: item = .picture(try PickedPhoto.importImage(source.file.staging.url))
                    case .video: item = .video(try await PickedVideo.importStagedMovie(source.file))
                    case .file:
                        if source.file.staging.expectedBytes > UInt64(OutgoingFile.maxBytes) {
                            guard allowDisk else { throw FileChoiceError.tooLarge }
                            item = .file(.disk(source.file))
                        } else {
                            let file = try OutgoingFile.read(source.file.staging.url, limit: Int(min(memory, UInt64(OutgoingFile.maxBytes))))
                            item = .file(.ordinary(file))
                        }
                    }
                    guard item.memoryBytes <= memory, item.ready else { throw FileChoiceError.tooLarge }
                    memory -= item.memoryBytes
                    items.append(item)
                } catch is CancellationError { throw CancellationError() }
                catch { throw ConversationFileImport.Issue.item(index + 1, source.kind) }
            }
            try Task.checkCancellation()
            if budget.explicitlyCancelled { throw CancellationError() }
            guard ConversationAttachmentDraft(items) != nil else { throw ConversationFileImport.Issue.invalidSelection }
            return items
        } onCancel: { self.cancel() }
    }
}

/// One revision represents the exact attachment set being reviewed. Drafts
/// retain only picker-created objects in this process; they are not Codable.
struct ConversationAttachmentDraft: Identifiable {
    static let limit = 10
    static let maxThreads = 8

    let id = UUID()
    let items: [StagedConversationAttachment]
    let memoryBytes: UInt64
    let stagedBytes: UInt64

    init?(_ items: [StagedConversationAttachment]) {
        guard (1...Self.limit).contains(items.count), Set(items.map(\.id)).count == items.count,
              items.allSatisfy(\.ready) else { return nil }
        let memory = items.reduce(UInt64(0)) { $0 + $1.memoryBytes }
        let staged = items.reduce(UInt64(0)) { $0 + $1.stagedBytes }
        guard memory <= ReviewedFileBatch.memoryLimit, staged <= ReviewedFileBatch.totalLimit else { return nil }
        self.items = items
        self.memoryBytes = memory
        self.stagedBytes = staged
    }

    var containsOriginalMedia: Bool {
        items.contains { item in
            switch item {
            case .picture(let photo): return photo.picture.original != nil
            case .video(let video): return video.payload.original != nil
            case .file: return false
            }
        }
    }

    func reviewing(_ order: [UUID]) -> Self? {
        let source = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let selected = order.compactMap { source[$0] }
        guard selected.count == order.count else { return nil }
        return .init(selected)
    }
}

struct AttachmentBatchText {
    let input: ConversationComposerDraft
    let composerRevision: UUID?
}

enum AttachmentBatchKind: Equatable { case picture, file, video, mixed }

struct AttachmentBatchProgress: Equatable {
    let kind: AttachmentBatchKind
    let recipient: String
    let total: Int
    var confirmed = 0
}

enum AttachmentBatchResult: Equatable {
    enum Stop: Equatable { case interrupted, notSubmitted, rejected, needsReview }
    case notStarted
    case complete(Int)
    case stopped(confirmed: Int, total: Int, reason: Stop)
}

struct DiskFileSubmission {
    let delivery: TextDelivery
    let file: DiskOutgoingFile
    let confirmedRecipient: String
}

@MainActor
protocol DiskFileSubmissionDriver {
    var account: String { get }
    func submitDiskFile(_ input: DiskFileSubmission) async -> TextSubmissionOutcome
}

struct DiskFileProgress: Equatable {
    let recipient: String
    let operation: String
    let total: UInt64
    let bytes: UInt64
    let stage: UInt8

    var title: String {
        switch stage {
        case 2: AppLanguage.text("正在准备上传…")
        case 3: AppLanguage.text("正在加密上传…")
        case 4: AppLanguage.text("正在回读校验…")
        case 5: AppLanguage.text("正在提交消息…")
        default: AppLanguage.text("正在校验所选文件…")
        }
    }
    var isDeterminate: Bool { (stage == 1 || stage == 3 || stage == 4) && total > 0 }
}
/// Device policy, stored inside the protected inbox for exactly one account.
struct MediaDownloadPolicy: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Sendable {
        case off, wifi, cellular, any

        var title: String {
            switch self {
            case .off: AppLanguage.text("都不允许（仅手动）")
            case .wifi: AppLanguage.text("仅 Wi-Fi")
            case .cellular: AppLanguage.text("仅移动流量")
            case .any: AppLanguage.text("Wi-Fi 和移动流量")
            }
        }
    }

    static let mib: UInt64 = 1024 * 1024
    static let limits: [UInt64] = [mib, 2 * mib, 5 * mib, 10 * mib]
    static let categoryLimits: [UInt64] = [0, 512 * 1024] + limits + [20 * mib, 50 * mib]
    enum Category: String, CaseIterable, Codable, Sendable {
        case picture, video, voice, sticker, file
        var title: String {
            switch self {
            case .picture: AppLanguage.text("图片")
            case .video: AppLanguage.text("视频")
            case .voice: AppLanguage.text("语音")
            case .sticker: AppLanguage.text("表情")
            case .file: AppLanguage.text("文件")
            }
        }
    }
    static let maxQueued = 12
    static let maxCacheBytes = 32 * mib
    static let maxCacheItems = 12

    var mode: Mode = .wifi
    var loadVisiblePreviews: Bool? = nil
    var limitBytes: UInt64 = 2 * Self.mib
    // The old single limit remains the default for each unconfigured category.
    var categoryOverrides: [Category: UInt64]? = nil
    var isValid: Bool {
        Self.limits.contains(limitBytes) && (categoryOverrides?.values.allSatisfy(Self.categoryLimits.contains) ?? true)
    }
    func limit(for category: Category) -> UInt64 { categoryOverrides?[category] ?? limitBytes }
    mutating func setLimit(_ bytes: UInt64, for category: Category) {
        guard Self.categoryLimits.contains(bytes) else { return }
        var values = categoryOverrides ?? [:]
        values[category] = bytes
        categoryOverrides = values
    }
    var visiblePreviewsEnabled: Bool { loadVisiblePreviews != false }

    var allowsWifi: Bool {
        get { mode == .wifi || mode == .any }
        set { updateNetwork(wifi: newValue, cellular: allowsCellular) }
    }

    var allowsCellular: Bool {
        get { mode == .cellular || mode == .any }
        set { updateNetwork(wifi: allowsWifi, cellular: newValue) }
    }

    private mutating func updateNetwork(wifi: Bool, cellular: Bool) {
        switch (wifi, cellular) {
        case (true, true):
            mode = .any
            loadVisiblePreviews = true
        case (true, false):
            mode = .wifi
            loadVisiblePreviews = true
        case (false, true):
            mode = .cellular
            loadVisiblePreviews = true
        case (false, false):
            mode = .off
            loadVisiblePreviews = false
        }
    }

    var wifiOnly: Self {
        var result = self
        if result.mode == .any { result.mode = .wifi }
        return result
    }

    var visiblePolicy: Self {
        if mode == .off && visiblePreviewsEnabled {
            var result = self
            result.mode = .wifi
            result.limitBytes = Self.mib
            return result
        }
        return self
    }

    func allows(_ network: MediaDownloadNetwork, foreground: Bool) -> Bool {
        guard foreground && isValid && mode != .off && network.available && !network.constrained else {
            return false
        }
        switch mode {
        case .off: return false
        case .wifi: return network.wifi && !network.expensive && !network.cellular
        case .cellular: return network.cellular && !network.wifi
        case .any: return network.wifi || network.cellular
        }
    }

    func admits(_ size: UInt64?, for category: Category? = nil) -> Bool {
        guard mode != .off, isValid, let size else { return false }
        return size > 0 && size <= (category.map(limit(for:)) ?? limitBytes)
    }
}

enum ConversationMediaTileSize {
    static let landscape = CGSize(width: 210, height: 145)
    static let portrait = CGSize(width: 145, height: 200)

    static func fitting(width: Int, height: Int) -> CGSize {
        width > 0 && height > width ? portrait : landscape
    }
}

struct MediaDownloadNetwork: Equatable, Sendable {
    var available = false
    var wifi = false
    var cellular = false
    var expensive = false
    var constrained = false
}

enum AutomaticMediaOffer: Equatable {
    case file(AttachedFile)
    case original(AttachedPicture, bytes: UInt64)
    case movie(AttachedVideo, VideoCopy)
    case moviePoster(AttachedVideo, bytes: UInt64)
    case preview(AttachedPicture, PictureVariant, bytes: UInt64)
    case voice(AttachedVoice, bytes: UInt64)
    case sticker(AttachedSticker, bytes: UInt64, reserved: UInt64? = nil)
    case stickerThumbnail(AttachedSticker, bytes: UInt64)

    var bytes: UInt64 {
        switch self {
        case .file(let file): file.byteCount ?? 0
        case .original(_, let bytes): bytes
        case .movie(_, let copy): copy.byteCount
        case .sticker(_, let bytes, let reserved): reserved ?? bytes
        case .preview(_, _, let bytes), .moviePoster(_, let bytes), .voice(_, let bytes), .stickerThumbnail(_, let bytes): bytes
        }
    }

    var exactTransferLength: UInt64? {
        switch self {
        case .file, .original, .movie: bytes > 0 ? bytes : nil
        case .preview, .moviePoster, .voice, .sticker, .stickerThumbnail: nil
        }
    }
}

struct AutomaticMediaItem: Equatable {
    struct Slot: Hashable {
        enum Kind: Hashable {
            case file, original, movie(VideoKind), moviePoster, preview(PictureVariant), voice, sticker, stickerThumbnail

            var downloadCategory: MediaDownloadPolicy.Category {
                switch self {
                case .file: .file
                case .original, .preview: .picture
                case .movie, .moviePoster: .video
                case .voice: .voice
                case .sticker, .stickerThumbnail: .sticker
                }
            }

            // Stable bits for the per-message arrival queue; do not renumber.
            var arrivalBit: Int64 {
                switch self {
                case .file: 1 << 0
                case .original: 1 << 1
                case .movie(.standard): 1 << 2
                case .movie(.original): 1 << 3
                case .moviePoster: 1 << 4
                case .preview(.thumbnail): 1 << 5
                case .preview(.standard): 1 << 6
                case .preview(.original): 1 << 7
                case .voice: 1 << 8
                case .sticker: 1 << 9
                case .stickerThumbnail: 1 << 10
                }
            }

            var title: String {
                switch self {
                case .file: AppLanguage.text("文件")
                case .original: AppLanguage.text("原图")
                case .movie(let copy): copy == .original ? AppLanguage.text("原始视频") : AppLanguage.text("标准视频")
                case .preview: AppLanguage.text("图片预览")
                case .moviePoster: AppLanguage.text("视频封面")
                case .voice: AppLanguage.text("语音")
                case .sticker: AppLanguage.text("表情")
                case .stickerThumbnail: AppLanguage.text("表情缩略图")
                }
            }
        }
        let key: MessageKey
        let kind: Kind
    }
    let key: MessageKey
    let offer: AutomaticMediaOffer

    var slot: Slot {
        let kind: Slot.Kind
        switch offer {
        case .file: kind = .file
        case .original: kind = .original
        case .movie(_, let copy): kind = .movie(copy.kind)
        case .moviePoster: kind = .moviePoster
        case .preview(_, let variant, _): kind = .preview(variant)
        case .voice: kind = .voice
        case .sticker: kind = .sticker
        case .stickerThumbnail: kind = .stickerThumbnail
        }
        return .init(key: key, kind: kind)
    }

    enum Trigger { case arrival, visibleHistory }

    var isInlinePreview: Bool {
        switch offer {
        case .preview, .moviePoster, .sticker, .stickerThumbnail: true
        default: false
        }
    }

    func policy(_ settings: MediaDownloadPolicy) -> MediaDownloadPolicy {
        isInlinePreview ? settings.visiblePolicy : settings
    }

    static func visibleEnough(_ frame: CGRect, in viewport: CGSize) -> Bool {
        guard frame.height > 0, viewport.height > 0 else { return false }
        let clipped = frame.intersection(CGRect(origin: .zero, size: viewport))
        return !clipped.isEmpty && clipped.height >= min(frame.height, viewport.height) * 0.35
    }

    static func supportsDurableArrival(_ row: ChatMessage) -> Bool {
        guard !row.isLocal, !row.outgoing, TextDelivery.validServerID(row.id),
              ConversationReadBoundary.validThread(row.threadID) else { return false }
        return supportsVisibleHistory(row) || row.attachedFile?.protectedPacket != nil
    }

    static func supportsVisibleHistory(_ row: ChatMessage) -> Bool {
        guard !row.isLocal, TextDelivery.validServerID(row.id) else { return false }
        return (row.attachedImage.map {
            $0.protectedPacket != nil && !$0.variants.isEmpty
        } ?? false) || (row.attachedVideo.map {
            $0.protectedPacket != nil && !$0.copies.isEmpty
        } ?? false) || row.attachedVoice?.protectedPacket != nil || row.attachedSticker?.hasRenderableSource == true
    }

    static func plans(_ row: ChatMessage, policy: MediaDownloadPolicy, trigger: Trigger = .arrival,
                      previewsOnly: Bool = false, originalBytes: () -> UInt64?, reservation: (String, Data) -> UInt64? = { _, _ in nil }) -> [Self] {
        guard !row.isLocal, !row.outgoing || trigger == .visibleHistory, TextDelivery.validServerID(row.id),
              policy.mode != .off, policy.isValid, ConversationReadBoundary.validThread(row.threadID) else { return [] }
        let previewsOnly = previewsOnly || trigger == .visibleHistory
        func selected(_ offer: AutomaticMediaOffer) -> Self { .init(key: row.key, offer: offer) }
        if let file = row.attachedFile, file.isValid, file.protectedPacket != nil, policy.admits(file.byteCount, for: .file) {
            return trigger == .arrival ? [selected(.file(file))] : []
        }
        if let picture = row.attachedImage, picture.isValid, let packet = picture.protectedPacket {
            var results: [Self] = []
            let previews: [PictureVariant] = trigger == .visibleHistory ? [.thumbnail, .standard] : [.standard, .thumbnail]
            for variant in previews where picture.variants.contains(variant) {
                if let bytes = reservation(variant.rawValue, packet), policy.admits(bytes, for: .picture) {
                    results.append(selected(.preview(picture, variant, bytes: bytes)))
                    if trigger == .arrival { break }
                }
            }
            if trigger == .arrival, let bytes = originalBytes(), policy.admits(bytes, for: .picture) {
                results.append(selected(.original(picture, bytes: bytes)))
            }
            return results
        }
        if let movie = row.attachedVideo, movie.isValid, let packet = movie.protectedPacket {
            if trigger == .visibleHistory, let bytes = reservation("video_poster", packet), policy.admits(bytes, for: .video) {
                return [selected(.moviePoster(movie, bytes: bytes))]
            }
            guard !previewsOnly else { return [] }
            let candidate = movie.copies.first(where: { $0.kind == .standard && policy.admits($0.byteCount, for: .video) })
                ?? (trigger == .arrival ? movie.copies.first(where: { $0.kind == .original && policy.admits($0.byteCount, for: .video) }) : nil)
            return candidate.map { [selected(.movie(movie, $0))] } ?? []
        }
        if !previewsOnly, let voice = row.attachedVoice, voice.isValid, let packet = voice.protectedPacket,
           let bytes = reservation("voice", packet), policy.admits(bytes, for: .voice) {
            return [selected(.voice(voice, bytes: bytes))]
        }
        if let sticker = row.attachedSticker, sticker.isValid {
            var plans: [Self] = []
            if let packet = sticker.thumbnailPacket, let bytes = reservation("sticker_thumbnail", packet), policy.admits(bytes, for: .sticker) {
                plans.append(selected(.stickerThumbnail(sticker, bytes: bytes)))
            }
            if let packet = sticker.protectedPacket, let reserved = reservation("sticker", packet), policy.admits(reserved, for: .sticker),
               let length = reservation("sticker_length", packet), (1...reserved).contains(length) {
                plans.append(selected(.sticker(sticker, bytes: length, reserved: reserved)))
            }
            return plans
        }
        return []
    }
}

/// A visible history request is withdrawn if its row leaves the viewport
/// before work starts. Live arrivals keep their existing priority. Remember
/// a bounded set of attempted slots to avoid loops while scrolling.
struct AutomaticMediaQueue {
    private struct Waiting {
        let item: AutomaticMediaItem
        let visibleReader: UUID?
    }

    static let maxHistoryAttempts = 256
    private var waiting: [Waiting] = []
    private var attempted: Set<AutomaticMediaItem.Slot> = []
    private var attemptOrder: [AutomaticMediaItem.Slot] = []
    var items: [AutomaticMediaItem] { waiting.map(\.item) }
    var first: AutomaticMediaItem? { waiting.first?.item }
    var count: Int { waiting.count }

    func hasRoom(for reader: UUID?) -> Bool {
        count < MediaDownloadPolicy.maxQueued || (reader == nil && waiting.last?.visibleReader != nil)
    }

    mutating func enqueue(_ item: AutomaticMediaItem, visibleReader: UUID?) {
        guard !attempted.contains(item.slot) else { return }
        if let i = waiting.firstIndex(where: { $0.item.slot == item.slot }) {
            guard visibleReader == nil, waiting[i].visibleReader != nil else { return }
            waiting.remove(at: i)
        }
        guard hasRoom(for: visibleReader) else { return }
        if count == MediaDownloadPolicy.maxQueued { waiting.removeLast() }
        let entry = Waiting(item: item, visibleReader: visibleReader)
        if visibleReader == nil, let firstHistory = waiting.firstIndex(where: { $0.visibleReader != nil }) {
            waiting.insert(entry, at: firstHistory)
        } else {
            waiting.append(entry)
        }
    }

    mutating func takePreferred(visibleOnly: Bool = false, maximum: UInt64) -> AutomaticMediaItem? {
        let eligible = waiting.indices.filter {
            (!visibleOnly || waiting[$0].visibleReader != nil) && waiting[$0].item.offer.bytes <= maximum
        }
        guard let index = eligible.min(by: {
            waiting[$0].item.offer.bytes < waiting[$1].item.offer.bytes
        }) else { return nil }
        return take(at: index)
    }

    mutating func takeFirst() -> AutomaticMediaItem? {
        guard !waiting.isEmpty else { return nil }
        return take(at: waiting.startIndex)
    }

    private mutating func take(at index: Int) -> AutomaticMediaItem {
        let next = waiting.remove(at: index).item
        if attempted.insert(next.slot).inserted {
            attemptOrder.append(next.slot)
            if attemptOrder.count > Self.maxHistoryAttempts { attempted.remove(attemptOrder.removeFirst()) }
        }
        return next
    }

    mutating func removeVisible(reader: UUID) {
        waiting.removeAll { $0.visibleReader == reader }
    }

    mutating func clearPending() { waiting.removeAll() }

    mutating func requeue(_ item: AutomaticMediaItem, visibleReader: UUID? = nil) {
        attempted.remove(item.slot)
        attemptOrder.removeAll { $0 == item.slot }
        enqueue(item, visibleReader: visibleReader)
    }

    mutating func retain(_ keep: (AutomaticMediaItem) -> Bool) {
        waiting.removeAll { !keep($0.item) }
    }
}

/// Activity is in-memory and scoped to one connected inbox. The UI gets only
/// the message/variant slot and progress, never the protected source packet.
struct AutomaticMediaActivity {
    enum Phase: Equatable {
        case fetching
        case receiving(bytes: UInt64, total: UInt64)
        case verifying
        case unavailable
        case connectionLimit
    }

    struct Row: Identifiable, Equatable {
        let id: AutomaticMediaItem.Slot
        let phase: Phase
        var diagnostic: DownloadDiagnostic? = nil
    }

    private var activeItems: [(item: AutomaticMediaItem, phase: Phase)] = []
    private var recent: [(item: AutomaticMediaItem, phase: Phase, diagnostic: DownloadDiagnostic?)] = []
    var active: Row? { activeItems.first.map { .init(id: $0.item.slot, phase: $0.phase) } }
    var activeRows: [Row] { activeItems.map { .init(id: $0.item.slot, phase: $0.phase) } }
    var issues: [Row] { recent.map { .init(id: $0.item.slot, phase: $0.phase, diagnostic: $0.diagnostic) } }

    func isActive(_ slot: AutomaticMediaItem.Slot) -> Bool {
        activeItems.contains { $0.item.slot == slot }
    }

    func row(for slot: AutomaticMediaItem.Slot) -> Row? {
        activeItems.first(where: { $0.item.slot == slot }).map { .init(id: $0.item.slot, phase: $0.phase) }
    }

    func rows(for key: MessageKey, matching: (AutomaticMediaItem) -> Bool = { _ in true }) -> [Row] {
        let activeMatches = activeItems.compactMap { item, phase in
            item.key == key && matching(item) ? Row(id: item.slot, phase: phase) : nil
        }
        return activeMatches + recent.compactMap { item, phase, diagnostic in
            item.key == key && matching(item) ? Row(id: item.slot, phase: phase, diagnostic: diagnostic) : nil
        }
    }

    mutating func begin(_ item: AutomaticMediaItem) {
        clearIssue(item.slot)
        activeItems.removeAll { $0.item.slot == item.slot }
        let phase: Phase = item.offer.exactTransferLength.map { .receiving(bytes: 0, total: $0) } ?? .fetching
        activeItems.append((item, phase))
    }

    /// Count only bytes actually written to the scoped staging file. Reaching
    /// the advertised length is not proof of a verified download.
    mutating func report(_ stagedBytes: UInt64, for item: AutomaticMediaItem) {
        guard let idx = activeItems.firstIndex(where: { $0.item == item }),
              let total = item.offer.exactTransferLength,
              case .receiving(let previous, _) = activeItems[idx].phase,
              stagedBytes > previous, stagedBytes <= total else { return }
        activeItems[idx].phase = stagedBytes == total ? .verifying : .receiving(bytes: stagedBytes, total: total)
    }

    mutating func finish(_ item: AutomaticMediaItem, failed: Bool, diagnostic: DownloadDiagnostic? = nil) {
        guard let idx = activeItems.firstIndex(where: { $0.item == item }) else { return }
        activeItems.remove(at: idx)
        if failed { recordIssue(item, .unavailable, diagnostic: diagnostic) }
    }

    mutating func skipForConnectionLimit(_ item: AutomaticMediaItem) {
        recordIssue(item, .connectionLimit)
    }

    mutating func clearIssue(_ slot: AutomaticMediaItem.Slot) {
        recent.removeAll { $0.item.slot == slot }
    }

    /// Returns whether an in-flight source disappeared (including a recall).
    mutating func retain(where keep: (AutomaticMediaItem) -> Bool) -> Bool {
        recent.removeAll { !keep($0.item) }
        let before = activeItems.count
        activeItems.removeAll { !keep($0.item) }
        return activeItems.count < before
    }

    private mutating func recordIssue(_ item: AutomaticMediaItem, _ phase: Phase, diagnostic: DownloadDiagnostic? = nil) {
        clearIssue(item.slot)
        recent.insert((item, phase, diagnostic), at: 0)
        if recent.count > MediaDownloadPolicy.maxQueued { recent.removeLast() }
    }
}

enum AutomaticMediaCopy {
    case file(AttachmentStaging)
    case original(StagedOriginalPicture)
    case movie(StagedVideo)
    case preview(PicturePresentation)
    case voice(Data)
    case sticker(Data)

    var ready: Bool {
        switch self {
        case .file(let file): file.ready
        case .original(let photo): photo.ready
        case .movie(let video): video.ready
        case .preview(let image): !image.images.isEmpty
        case .voice(let wave): VoiceWave.accepts(wave)
        case .sticker(let bytes): (1...StickerFrames.receiveLimit).contains(bytes.count)
        }
    }

    var storageBytes: UInt64 {
        switch self {
        case .file(let copy): copy.expectedBytes
        case .original(let copy): copy.byteCount
        case .movie(let copy): copy.byteCount
        case .preview(let image):
            image.images.reduce(0) { $0 + UInt64($1.bytesPerRow) * UInt64($1.height) }
        case .voice(let bytes), .sticker(let bytes): UInt64(bytes.count)
        }
    }

    func matches(_ offer: AutomaticMediaOffer) -> Bool {
        guard ready else { return false }
        switch (self, offer) {
        case (.file(let copy), .file(let file)):
            return copy.name == file.name && copy.expectedBytes == file.byteCount
        case (.original(let copy), .original(_, let bytes)):
            return copy.byteCount == bytes
        case (.movie(let movie), .movie(_, let copy)):
            return copy.kind == .standard ? (1...AttachedVideo.maxReceiveBytes).contains(movie.byteCount)
                : movie.byteCount == copy.byteCount
        case (.preview, .preview), (.voice, .voice):
            return true
        case (.preview(let frames), .stickerThumbnail), (.preview(let frames), .moviePoster):
            return frames.images.count == 1
        case (.sticker(let bytes), .sticker(_, let length, _)):
            return UInt64(bytes.count) == length
        default: return false
        }
    }
}

/// Owns only already-verified temporary media. No payload or paths are
/// persisted in the inbox, and dropping the cache releases its staging files.
struct AutomaticMediaCache {
    struct Entry {
        let item: AutomaticMediaItem
        let copy: AutomaticMediaCopy
    }
    private(set) var entries: [Entry] = []
    private var bySlot: [AutomaticMediaItem.Slot: Entry] = [:]
    private(set) var bytes: UInt64 = 0

    func entry(for slot: AutomaticMediaItem.Slot) -> Entry? {
        bySlot[slot]
    }

    mutating func retain(where keep: (AutomaticMediaItem) -> Bool) {
        entries.removeAll { !keep($0.item) || !$0.copy.ready }
        bySlot.removeAll(keepingCapacity: true)
        var total: UInt64 = 0
        for entry in entries {
            bySlot[entry.item.slot] = entry
            total += entry.copy.storageBytes
        }
        bytes = total
    }

    mutating func insert(_ item: AutomaticMediaItem, copy: AutomaticMediaCopy) {
        let stored = copy.storageBytes
        guard copy.matches(item.offer), (1...MediaDownloadPolicy.maxCacheBytes).contains(stored) else { return }
        if let existing = bySlot.removeValue(forKey: item.slot) {
            entries.removeAll { $0.item.slot == item.slot }
            bytes &-= existing.copy.storageBytes
        }
        while !entries.isEmpty && (entries.count >= MediaDownloadPolicy.maxCacheItems ||
                bytes + stored > MediaDownloadPolicy.maxCacheBytes) {
            let removed = entries.removeFirst()
            bySlot.removeValue(forKey: removed.item.slot)
            bytes &-= removed.copy.storageBytes
        }
        let entry = Entry(item: item, copy: copy)
        entries.append(entry)
        bySlot[item.slot] = entry
        bytes += stored
    }
}

/// A local preview requires an exact accepted send in this account and thread.
struct SentMediaReference: Equatable, Hashable, Identifiable, Sendable {
    enum Kind: String, Sendable {
        case picture, video, file, voice, sticker
        var title: String {
            switch self {
            case .picture: AppLanguage.text("图片")
            case .video: AppLanguage.text("视频")
            case .file: AppLanguage.text("文件")
            case .voice: AppLanguage.text("语音")
            case .sticker: AppLanguage.text("表情")
            }
        }
    }
    let account: String
    let key: MessageKey
    let operation: String
    let kind: Kind
    let filename: String
    var id: Self { self }

    func slot(poster: Bool = false) -> AccountMediaCache.Slot {
        .init(account: account, key: key,
              variant: "sent-" + kind.rawValue + (poster ? "-poster" : ""), packet: Data(operation.utf8))
    }

    func staged(in cache: AccountMediaCache = .shared) async -> AttachmentStaging? {
        guard let stage = try? AttachmentStaging(name: filename, boundary: .atMost(AttachedFile.maxDownloadBytes),
                                                  readable: false),
              await cache.restore(slot(), to: stage, formats: [kind.rawValue]) != nil else { return nil }
        return stage
    }
}

enum SentMediaSource: Sendable {
    case picture(OutgoingPicture), video(OutgoingVideo), file(PickedOutgoingFile), voice(OutgoingVoice), sticker(OutgoingSticker)

    func cache(at reference: SentMediaReference, in cache: AccountMediaCache = .shared) async {
        let data: Data
        switch (self, reference.kind) {
        case (.picture(let picture), .picture): data = picture.jpeg
        case (.video(let video), .video):
            // The prepared playback copy has already been validated for sending.
            await cache.save(reference.slot(poster: true), data: video.poster, format: "jpeg")
            data = video.movie
        case (.file(.ordinary(let file)), .file): data = file.bytes
        case (.file(.disk(let file)), .file):
            await cache.save(reference.slot(), staging: file.staging, url: file.staging.url,
                             receipt: .init(byteCount: file.staging.expectedBytes, sha256: file.sha256),
                             format: reference.kind.rawValue)
            return
        case (.voice(let voice), .voice): data = voice.wav
        case (.sticker(let sticker), .sticker): data = sticker.original
        default: return
        }
        await cache.save(reference.slot(), data: data, format: reference.kind.rawValue)
    }
}

enum DownloadCacheCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case pictures, videos, files, voice, stickers, forwarded, uncategorized, avatars, temporary

    var id: Self { self }
    var title: String {
        switch self {
        case .pictures: AppLanguage.text("图片")
        case .videos: AppLanguage.text("视频")
        case .files: AppLanguage.text("文件")
        case .voice: AppLanguage.text("语音")
        case .stickers: AppLanguage.text("表情")
        case .forwarded: AppLanguage.text("合并转发媒体")
        case .uncategorized: AppLanguage.text("旧版未分类缓存")
        case .avatars: AppLanguage.text("头像")
        case .temporary: AppLanguage.text("遗留临时文件")
        }
    }

    /// Same stable per-message bits as AutomaticMediaItem.Slot.Kind.
    var arrivalMask: Int64 {
        switch self {
        case .pictures: (1 << 1) | (1 << 5) | (1 << 6) | (1 << 7)
        case .videos: (1 << 2) | (1 << 3) | (1 << 4)
        case .files: 1 << 0
        case .voice: 1 << 8
        case .stickers: (1 << 9) | (1 << 10)
        case .forwarded, .uncategorized, .avatars, .temporary: 0
        }
    }

    static func fromVariant(_ variant: String) -> Self {
        let name = variant.hasPrefix("quote-") ? String(variant.dropFirst(6)) : variant
        if name.hasPrefix("forwarded-") { return .forwarded }
        if name.hasPrefix("picture") || name == "sent-picture" { return .pictures }
        if name.hasPrefix("video") || name == "channels-video" || name.hasPrefix("sent-video") { return .videos }
        if name.hasPrefix("voice") || name == "sent-voice" { return .voice }
        if name.hasPrefix("sticker") || name == "sent-sticker" { return .stickers }
        return name == "file" || name == "sent-file" ? .files : .uncategorized
    }

    static func legacyFormat(_ format: String) -> Self {
        switch format {
        case "jpg", "png", "webp", "gif", "wxgf", "picture": .pictures
        case "video", "mp4", "mov": .videos
        case "file": .files
        case "voice": .voice
        case "sticker": .stickers
        default: .uncategorized
        }
    }
}

/// A disposable, per-account copy of verified media. A slot
/// includes the exact message, offered variant and authenticated packet digest.
/// Staging/verification still own the bytes used for presentation or export.
actor AccountMediaCache {
    static let shared = AccountMediaCache()
    static let maxBytes: UInt64 = 768 * MediaDownloadPolicy.mib
    static let cacheLimits: [UInt64] = [256, 512, 768, 1024, 2048, 4096].map { $0 * MediaDownloadPolicy.mib }
    static let maxEntries = 256
    static let maxAge: TimeInterval = 14 * 24 * 3600
    private let testRoot: URL?
    private let entryLimit: Int
    private var indexedRoots: [URL: Date] = [:]

    init(root: URL? = nil, entryLimit: Int = AccountMediaCache.maxEntries) {
        testRoot = root
        self.entryLimit = min(Self.maxEntries, max(1, entryLimit))
    }

    struct Slot: Sendable, Equatable {
        fileprivate let account: String
        fileprivate let name: String
        fileprivate let category: DownloadCacheCategory

        init(account: String, key: MessageKey, variant: String, packet: Data) {
            self.category = .fromVariant(variant)
            self.account = Self.hash(Data(account.utf8))
            self.name = Self.prefix(key) + Self.hash(Data(variant.utf8) + Data([0]) + packet)
        }

        fileprivate static func prefix(_ key: MessageKey) -> String {
            hash(Data("\(key.threadID.utf8.count):\(key.threadID)\(key.serverOrLocalID)".utf8)) + "-"
        }

        fileprivate static func hash(_ bytes: Data) -> String { MCPFileIdentity.digest(bytes) }
    }

    struct VerifiedOriginal: Sendable {
        let slot: Slot
        let receipt: AttachmentReceipt
        let format: String
    }

    struct Receipt: Codable, Sendable {
        let bytes: UInt64
        let sha256: String
        let format: String
        var category: DownloadCacheCategory? = nil
    }

    private func folder(_ account: String) throws -> URL {
        let root = try testRoot ?? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false).appendingPathComponent("XiaoeMeiAccountMedia-v1", isDirectory: true)
        return root.appendingPathComponent(account, isDirectory: true)
    }

    private func keptFolder(_ account: String) throws -> URL {
        let root = try testRoot ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false)
        return root.appendingPathComponent("XiaoeMeiKeptMedia-v1", isDirectory: true)
            .appendingPathComponent(account, isDirectory: true)
    }

    private func persistentFolder(_ account: String) throws -> URL {
        let root = try testRoot ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: false)
        return root.appendingPathComponent("XiaoeMeiPersistentMedia-v1", isDirectory: true)
            .appendingPathComponent(account, isDirectory: true)
    }

    private func limitKey(_ accountHash: String) -> String { "xiaomei.media.cacheLimit." + accountHash }

    private func byteLimit(_ accountHash: String) -> UInt64 {
        let value = UInt64(max(0, UserDefaults.standard.integer(forKey: limitKey(accountHash))))
        return Self.cacheLimits.contains(value) ? value : Self.maxBytes
    }

    func cacheLimit(account: String) -> UInt64 { byteLimit(Slot.hash(Data(account.utf8))) }

    /// Update only the disposable cache. Retained originals have a separate root.
    func setCacheLimit(_ bytes: UInt64, account: String, preserving slots: [Slot] = []) throws {
        guard Self.cacheLimits.contains(bytes), !Task.isCancelled else { throw FileChoiceError.tooLarge }
        let key = Slot.hash(Data(account.utf8))
        let directory = try folder(key)
        if FileManager.default.fileExists(atPath: directory.path) {
            let retained = Set(slots.lazy.filter { $0.account == key }.map(\.name))
            let index = try self.index(directory)
            try pruneIndexed(index, root: directory, reserving: 0, limit: bytes, preserving: retained)
        }
        UserDefaults.standard.set(Int(bytes), forKey: limitKey(key))
    }

    func keptStorageDirectory(account: String) -> URL? {
        try? keptFolder(Slot.hash(Data(account.utf8)))
    }

    func clearKept(account: String) throws {
        guard let root = keptStorageDirectory(account: account), !Task.isCancelled else { throw CancellationError() }
        do { try FileManager.default.removeItem(at: root) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    }

    func isKept(_ original: VerifiedOriginal) -> Bool {
        guard let (path, info, _) = entry(original.slot, formats: [original.format],
            cap: original.receipt.byteCount, kept: true), info.bytes == original.receipt.byteCount,
            info.sha256 == original.receipt.sha256 else { return false }
        return open(path, count: info.bytes) != nil
    }

    func setKept(_ keep: Bool, original: VerifiedOriginal, staging: AttachmentStaging, url: URL) throws {
        try Task.checkCancellation()
        let slot = original.slot
        if !keep {
            let item = try keptFolder(slot.account).appendingPathComponent(slot.name)
            do { try FileManager.default.removeItem(at: item) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
            return
        }
        let receipt = original.receipt
        guard receipt.isValid, staging.ready(at: url, confirmedBytes: receipt.byteCount),
              let input = open(url, count: receipt.byteCount) else { throw FileChoiceError.changed }
        try write(slot, bytes: receipt.byteCount, format: original.format, kept: true) { output in
            let digest = try transfer(input, count: receipt.byteCount, to: output)
            guard digest == receipt.sha256, staging.ready(at: url, confirmedBytes: receipt.byteCount)
            else { throw FileChoiceError.changed }
            return digest
        }
    }

    private var attributes: [FileAttributeKey: Any] {
        #if os(iOS)
        return [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]
        #else
        return [.posixPermissions: 0o700]
        #endif
    }

    private func open(_ url: URL, count: UInt64) -> FileHandle? {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              UInt64(exactly: info.st_size) == count else { return nil }
        return file
    }

    /// The immutable receipt anchors payload freshness. Never let an access
    /// update (including creating the marker) extend the verification lifetime.
    private func receipt(in directory: URL, at now: Date, allowExpired: Bool = false) -> (Receipt, Date)? {
        let metadata = directory.appendingPathComponent("receipt")
        guard let size = try? metadata.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...512).contains(size),
              let handle = open(metadata, count: UInt64(size)) else { return nil }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        let written = Self.date(info.st_mtimespec)
        guard allowExpired || (0...Self.maxAge).contains(now.timeIntervalSince(written)),
              let data = try? handle.read(upToCount: size + 1), data.count == size,
              let receipt = try? PropertyListDecoder().decode(Receipt.self, from: data),
              (1...AttachedFile.maxDownloadBytes).contains(receipt.bytes),
              AttachedFile.validDigest(receipt.sha256) else { return nil }
        return (receipt, written)
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }

    /// Read old access markers only while rebuilding the index. They never
    /// affect the verification lifetime or authorize use of a payload.
    private func legacyAccess(in directory: URL) -> Date? {
        let parent = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard parent >= 0 else { return nil }
        defer { Darwin.close(parent) }
        let descriptor = Darwin.openat(parent, "access", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size == 0 else { return nil }
        return Self.date(info.st_mtimespec)
    }

    private func entry(_ slot: Slot, formats: Set<String>, cap: UInt64, kept: Bool = false, persistent: Bool = false) -> (URL, Receipt, Date)? {
        guard !Task.isCancelled,
              let root = try? (persistent ? persistentFolder(slot.account) : (kept ? keptFolder(slot.account) : folder(slot.account))) else { return nil }
        let dir = root.appendingPathComponent(slot.name)
        guard let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink == false else { return nil }
        guard let (receipt, written) = receipt(in: dir, at: Date(), allowExpired: kept || persistent) else {
            if !kept && !persistent { indexedRoots.removeValue(forKey: root) }
            return nil
        }
        guard receipt.bytes <= cap, formats.contains(receipt.format) else { return nil }
        return (dir.appendingPathComponent("payload"), receipt, written)
    }

    private func rootStamp(_ directory: URL) -> Date? {
        // Fetch attributes directly; URL resource values can retain a cached stamp.
        (try? FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate]) as? Date
    }

    private func index(_ directory: URL) throws -> MediaCacheIndex {
        let manager = FileManager.default
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw InboxError.invalidSnapshot }
        let indexDirectory = directory.appendingPathComponent(MediaCacheIndex.directoryName, isDirectory: true)
        var exists = manager.fileExists(atPath: indexDirectory.appendingPathComponent("media.sqlite3").path)
        try manager.createDirectory(at: indexDirectory, withIntermediateDirectories: true, attributes: self.attributes)
        let index: MediaCacheIndex
        do { index = try MediaCacheIndex(directory: indexDirectory) }
        catch {
            guard MediaCacheIndex.isCorrupt(directory: indexDirectory) else { throw error }
            try manager.removeItem(at: indexDirectory)
            try manager.createDirectory(at: indexDirectory, withIntermediateDirectories: false, attributes: self.attributes)
            index = try MediaCacheIndex(directory: indexDirectory)
            exists = false
        }
        if !exists || indexedRoots[directory] == nil || indexedRoots[directory] != rootStamp(directory) {
            let old = Dictionary(uniqueKeysWithValues: try index.entries().map { ($0.slot, $0) })
            let rows = try scan(directory, excluding: nil, lastUsed: old)
            try index.replace(with: rows)
            if indexedRoots.count >= 24, indexedRoots[directory] == nil { indexedRoots.removeAll(keepingCapacity: true) }
            indexedRoots[directory] = rootStamp(directory)
        }
        return index
    }

    private func noteUse(_ slot: Slot, bytes: UInt64, verified: Date) {
        guard let root = try? folder(slot.account) else { return }
        do {
            try index(root).put(.init(slot: slot.name, bytes: bytes,
                                      verified: verified, accessed: max(verified, Date())))
        } catch {
            // Loss of the index never invalidates a successfully verified read.
            indexedRoots.removeValue(forKey: root)
        }
    }

    private func transfer(_ input: FileHandle, count: UInt64, to output: FileHandle) throws -> String {
        var remaining = count
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            let length = Int(min(remaining, 256 * 1024))
            guard let data = try input.read(upToCount: length), !data.isEmpty, data.count <= length
            else { throw FileChoiceError.changed }
            hash.update(data: data)
            try output.write(contentsOf: data)
            remaining -= UInt64(data.count)
        }
        guard (try input.read(upToCount: 1))?.isEmpty ?? true else { throw FileChoiceError.changed }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func hasCopy(_ slot: Slot, format: String) -> Bool {
        for kept in [true, false] {
            if let (path, receipt, _) = entry(slot, formats: [format], cap: AttachedFile.maxDownloadBytes, kept: kept),
               open(path, count: receipt.bytes) != nil { return true }
        }
        return false
    }

    func load(_ slot: Slot, format: String, maximum: Int) -> Data? {
        guard maximum > 0, maximum <= 32 * 1024 * 1024,
              let (path, info, written) = entry(slot, formats: [format], cap: UInt64(maximum)),
              let handle = open(path, count: info.bytes),
              let data = try? handle.read(upToCount: Int(info.bytes) + 1), data.count == Int(info.bytes),
              MCPFileIdentity.digest(data) == info.sha256, !Task.isCancelled else { return nil }
        noteUse(slot, bytes: info.bytes, verified: written)
        return data
    }

    func loadPersistent(_ slot: Slot, format: String, maximum: Int) -> Data? {
        guard maximum > 0, maximum <= 32 * 1024 * 1024,
              let (path, info, _) = entry(slot, formats: [format], cap: UInt64(maximum), persistent: true),
              let handle = open(path, count: info.bytes),
              let data = try? handle.read(upToCount: Int(info.bytes) + 1), data.count == Int(info.bytes),
              MCPFileIdentity.digest(data) == info.sha256, !Task.isCancelled else { return nil }
        return data
    }

    func savePersistent(_ slot: Slot, data: Data, format: String) {
        guard (1...32 * 1024 * 1024).contains(data.count) else { return }
        try? write(slot, bytes: UInt64(data.count), format: format, persistent: true) { output in
            try output.write(contentsOf: data)
            return MCPFileIdentity.digest(data)
        }
    }

    func restore(_ slot: Slot, to staging: AttachmentStaging, formats: Set<String>) -> Receipt? {
        guard staging.currentBytes == 0 else { return nil }
        for kept in [true, false] {
            guard let (path, info, written) = entry(slot, formats: formats, cap: staging.boundary.limit, kept: kept),
                  staging.expectedBytes == 0 || info.bytes == staging.expectedBytes,
                  let handle = open(path, count: info.bytes) else { continue }
            let output = FileHandle(fileDescriptor: staging.descriptor, closeOnDealloc: false)
            if (try? transfer(handle, count: info.bytes, to: output)) == info.sha256,
               !Task.isCancelled, staging.ready(at: staging.url, confirmedBytes: info.bytes) {
                if !kept { noteUse(slot, bytes: info.bytes, verified: written) }
                return info
            }
            // A damaged kept copy may fall back to the ordinary cache, never
            // publish it or leave unverified bytes in the next attempt.
            do {
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
            } catch { return nil }
        }
        return nil
    }

    func save(_ slot: Slot, data: Data, format: String) {
        guard (1...32 * 1024 * 1024).contains(data.count) else { return }
        try? write(slot, bytes: UInt64(data.count), format: format) { output in
            try output.write(contentsOf: data)
            return MCPFileIdentity.digest(data)
        }
    }

    func save(_ slot: Slot, staging: AttachmentStaging, url: URL, receipt: AttachmentReceipt, format: String) {
        guard receipt.isValid, staging.ready(at: url, confirmedBytes: receipt.byteCount),
              let input = open(url, count: receipt.byteCount) else { return }
        try? write(slot, bytes: receipt.byteCount, format: format) { output in
            let digest = try transfer(input, count: receipt.byteCount, to: output)
            guard digest == receipt.sha256, staging.ready(at: url, confirmedBytes: receipt.byteCount)
            else { throw FileChoiceError.changed }
            return digest
        }
    }

    private func write(_ slot: Slot, bytes: UInt64, format: String, kept: Bool = false, persistent: Bool = false,
                       copy: (FileHandle) throws -> String) throws {
        try Task.checkCancellation()
        guard (1...AttachedFile.maxDownloadBytes).contains(bytes) else { throw FileChoiceError.tooLarge }
        let limit = byteLimit(slot.account)
        guard kept || persistent || bytes <= limit else { return }
        let directory = try persistent ? persistentFolder(slot.account) : (kept ? keptFolder(slot.account) : folder(slot.account))
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        let index: MediaCacheIndex?
        if kept || persistent {
            var backupRoot = directory.deletingLastPathComponent()
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? backupRoot.setResourceValues(values)
            index = nil
        } else {
            do { index = try self.index(directory) }
            catch {
                indexedRoots.removeValue(forKey: directory)
                index = nil
            }
        }
        let temporary = directory.appendingPathComponent(".pending-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: attributes)
        defer { try? manager.removeItem(at: temporary) }
        let payload = temporary.appendingPathComponent("payload")
        let fd = payload.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600) } ?? -1
        }
        guard fd >= 0 else { throw FileChoiceError.notRegular }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        #if os(iOS)
        try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: payload.path)
        #endif
        let sha = try copy(output)
        try output.close()
        let encoded = try PropertyListEncoder().encode(Receipt(bytes: bytes, sha256: sha, format: format, category: slot.category))
        let receipt = temporary.appendingPathComponent("receipt")
        #if os(iOS)
        try encoded.write(to: receipt, options: [.atomic, .completeFileProtection])
        #else
        try encoded.write(to: receipt, options: .atomic)
        #endif
        try Task.checkCancellation()
        let target = directory.appendingPathComponent(slot.name)
        if kept || persistent {
            if manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: target)
            }
            return
        }
        if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
        if let index {
            do {
                try index.remove([slot.name])
                try pruneIndexed(index, root: directory, reserving: bytes, limit: limit)
            } catch {
                indexedRoots.removeValue(forKey: directory)
                _ = try prune(try scan(directory, excluding: temporary), root: directory, reserving: bytes, limit: limit)
            }
        } else {
            _ = try prune(try scan(directory, excluding: temporary), root: directory, reserving: bytes, limit: limit)
        }
        try manager.moveItem(at: temporary, to: target)
        if let index, indexedRoots[directory] != nil, let (_, written) = self.receipt(in: target, at: Date()) {
            do {
                try index.put(.init(slot: slot.name, bytes: bytes, verified: written, accessed: written))
                indexedRoots[directory] = rootStamp(directory)
            } catch {
                indexedRoots.removeValue(forKey: directory)
            }
        }
    }

    private func scan(_ directory: URL, excluding temporary: URL?,
                      lastUsed: [String: MediaCacheIndex.Entry] = [:]) throws -> [MediaCacheIndex.Entry] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let now = Date()
        var valid: [MediaCacheIndex.Entry] = []
        for item in entries where item.lastPathComponent != temporary?.lastPathComponent {
            let name = item.lastPathComponent
            guard name.hasPrefix(".pending-") || MediaCacheIndex.validSlot(name) else { continue }
            if MediaCacheIndex.validSlot(name),
               let values = try? item.resourceValues(forKeys: keys),
               values.isDirectory == true, values.isSymbolicLink == false,
               let (receipt, written) = receipt(in: item, at: now),
               open(item.appendingPathComponent("payload"), count: receipt.bytes) != nil {
                let last = lastUsed[name].flatMap { $0.verified == written && $0.bytes == receipt.bytes ? $0.accessed : nil }
                let accessed = (last ?? legacyAccess(in: item)).flatMap { (written...now).contains($0) ? $0 : nil } ?? written
                valid.append(.init(slot: name, bytes: receipt.bytes, verified: written, accessed: accessed))
            } else { try? manager.removeItem(at: item) }
        }
        return valid.sorted { ($0.accessed, $0.slot) < ($1.accessed, $1.slot) }
    }

    private func pruneIndexed(_ index: MediaCacheIndex, root: URL, reserving bytes: UInt64, limit: UInt64,
                              preserving: Set<String> = []) throws {
        let rows = try index.entries()
        let now = Date()
        let pressure = rows.count + (bytes > 0 ? 1 : 0) > entryLimit || rows.reduce(bytes) { $0 + $1.bytes } > limit
        var invalid: [String] = []
        let valid = rows.filter { row in
            if preserving.contains(row.slot) { return true }
            let folder = root.appendingPathComponent(row.slot)
            if !(0...Self.maxAge).contains(now.timeIntervalSince(row.verified)) ||
                (pressure && open(folder.appendingPathComponent("payload"), count: row.bytes) == nil) {
                try? FileManager.default.removeItem(at: folder)
                invalid.append(row.slot)
                return false
            }
            return true
        }
        let removed = try prune(valid, root: root, reserving: bytes, limit: limit, preserving: preserving)
        try index.remove(invalid + removed)
    }

    private func prune(_ rows: [MediaCacheIndex.Entry], root: URL, reserving bytes: UInt64, limit: UInt64,
                       preserving: Set<String> = []) throws -> [String] {
        let manager = FileManager.default
        var total = rows.reduce(bytes) { $0 + $1.bytes }
        var count = rows.count + (bytes > 0 ? 1 : 0)
        var removed: [String] = []
        for row in rows where count > entryLimit || total > limit {
            if preserving.contains(row.slot) { continue }
            try manager.removeItem(at: root.appendingPathComponent(row.slot))
            removed.append(row.slot)
            total -= row.bytes
            count -= 1
        }
        return removed
    }

    func remove(account: String, message: MessageKey) {
        guard let directory = try? folder(Slot.hash(Data(account.utf8))),
              let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let prefix = Slot.prefix(message)
        let matching = entries.filter { MediaCacheIndex.validSlot($0.lastPathComponent) && $0.lastPathComponent.hasPrefix(prefix) }
        for item in matching { try? FileManager.default.removeItem(at: item) }
        indexedRoots.removeValue(forKey: directory)
    }

    /// Remove only the selected private message copies from both disk roots.
    func removePrivateCopies(account: String, keys: Set<MessageKey>) throws {
        guard !keys.isEmpty else { return }
        let hash = Slot.hash(Data(account.utf8))
        let prefixes = Set(keys.map(Slot.prefix))
        let manager = FileManager.default
        for root in try [folder(hash), keptFolder(hash)] {
            guard manager.fileExists(atPath: root.path) else { continue }
            let entries = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for item in entries {
                let name = item.lastPathComponent
                guard MediaCacheIndex.validSlot(name), prefixes.contains(String(name.prefix(65))) else { continue }
                try manager.removeItem(at: item)
            }
            indexedRoots.removeValue(forKey: root)
            if manager.fileExists(atPath: root.appendingPathComponent(MediaCacheIndex.directoryName).path) {
                _ = try index(root)
            }
        }
    }

    func storageDirectory(account: String) -> URL? {
        try? folder(Slot.hash(Data(account.utf8)))
    }

    func persistentStorageDirectory(account: String) -> URL? {
        try? persistentFolder(Slot.hash(Data(account.utf8)))
    }

    func storageUsage(account: String) -> LocalStorageFootprint? {
        var total = LocalStorageFootprint()
        var any = false
        if let reg = storageDirectory(account: account).flatMap({ LocalStorageFootprint.read(at: $0) }) {
            total.merge(reg)
            any = true
        }
        if let per = persistentStorageDirectory(account: account).flatMap({ LocalStorageFootprint.read(at: $0) }) {
            total.merge(per)
            any = true
        }
        return any ? total : nil
    }

    private func categoryOfCacheEntry(_ item: URL) -> (DownloadCacheCategory, UInt64)? {
        guard MediaCacheIndex.validSlot(item.lastPathComponent),
              let info = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink == false else { return nil }
        guard let (meta, _) = receipt(in: item, at: .now, allowExpired: true) else { return (.uncategorized, 0) }
        return (meta.category ?? .legacyFormat(meta.format), meta.bytes)
    }

    func categoryBytes(account: String) -> [DownloadCacheCategory: UInt64] {
        var totals: [DownloadCacheCategory: UInt64] = [:]
        for root in [storageDirectory(account: account), persistentStorageDirectory(account: account)].compactMap({ $0 }) {
            guard let info = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink == false,
                  let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            else { continue }
            for item in entries {
                if let (category, bytes) = categoryOfCacheEntry(item) { totals[category, default: 0] += bytes }
            }
        }
        return totals
    }

    func clear(account: String, preserving slots: [Slot] = [], category: DownloadCacheCategory? = nil) -> Bool {
        let accountKey = Slot.hash(Data(account.utf8))
        let retained = Set(slots.lazy.filter { $0.account == accountKey }.map(\.name))
        let clearRoot: (URL, Bool) -> Bool = { root, hasIndex in
            let manager = FileManager.default
            if hasIndex { self.indexedRoots.removeValue(forKey: root) }
            if retained.isEmpty && category == nil {
                do { try manager.removeItem(at: root); return true }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return true }
                catch { return false }
            }
            guard let values = try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let contents = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
                return !manager.fileExists(atPath: root.path)
            }
            var complete = true
            for item in contents
                where item.lastPathComponent != MediaCacheIndex.directoryName && !retained.contains(item.lastPathComponent) {
                if let category, self.categoryOfCacheEntry(item)?.0 != category { continue }
                do { try manager.removeItem(at: item) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
                catch { complete = false }
            }
            if hasIndex && manager.fileExists(atPath: root.appendingPathComponent(MediaCacheIndex.directoryName).path) {
                _ = try? self.index(root)
            }
            return complete
        }
        var ok = true
        if let reg = try? folder(accountKey) { ok = clearRoot(reg, true) && ok }
        if let per = try? persistentFolder(accountKey) { ok = clearRoot(per, false) && ok }
        return ok
    }
}

/// Storage settings enumerate only app-owned, rebuildable roots.
enum LocalMediaStorage {
    static func removeRoot(_ root: URL) -> Bool {
        do { try FileManager.default.removeItem(at: root); return true }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
    }

    #if os(iOS)
    // Snapshotted before any of our three staging constructors create a file.
    // Files created this run may belong to a draft, a call, or an export.
    private static let abandoned: [URL] = {
        let fm = FileManager.default
        let prefixes = ["xiaomei-attachment-", "xiaomei-video-", "xiaomei-voice-"]
        return ((try? fm.contentsOfDirectory(at: fm.temporaryDirectory,
                     includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []).filter { url in
            let name = url.lastPathComponent
            guard let prefix = prefixes.first(where: { name.hasPrefix($0) }),
                  UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let meta = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            else { return false }
            return meta.isDirectory == true && meta.isSymbolicLink == false
        }
    }()

    static func captureAbandoned() { _ = abandoned }
    static func abandonedUsage() -> LocalStorageFootprint {
        var result = LocalStorageFootprint()
        let deadline = ContinuousClock.now + .milliseconds(350)
        for root in abandoned {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard !Task.isCancelled, remaining > .zero else { result.merge(nil); break }
            result.merge(LocalStorageFootprint.read(at: root, timeLimit: remaining))
        }
        return result
    }
    static func clearAbandoned() -> Bool {
        abandoned.map { removeRoot($0) }.allSatisfy { $0 }
    }
    #endif
}
