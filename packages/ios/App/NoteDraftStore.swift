import AVFoundation
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A private note draft, not a synced WeChat favorite.
struct NoteDraft: Codable, Equatable, Identifiable, Sendable {
    enum MediaKind: String, Sendable {
        case photo, video, pdf

        var maxBytes: Int {
            switch self {
            case .photo: 25 * 1_024 * 1_024
            case .video: 128 * 1_024 * 1_024
            case .pdf: FavoriteNotePDF.maxBytes
            }
        }

        fileprivate var extensions: Set<String> {
            switch self {
            case .photo: ["jpg", "jpeg", "png", "heic", "heif"]
            case .video: ["mp4", "mov", "m4v"]
            case .pdf: ["pdf"]
            }
        }
    }

    struct Block: Codable, Equatable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case text, photo, video, pdf, todo, divider, location, link }

        let id: UUID
        let kind: Kind
        var text: String
        var checked: Bool?
        fileprivate let fileExtension: String?
        fileprivate let byteCount: Int?
        let originalName: String?
        let locationReference: CloudFavoriteLocationReference?
        var linkAddress: String?

        init(text: String) { self.init(kind: .text, text: text) }

        static func todo(text: String, checked: Bool) -> Self { .init(kind: .todo, text: text, checked: checked) }
        static func divider() -> Self { .init(kind: .divider, text: "") }
        static func location(_ reference: CloudFavoriteLocationReference) -> Self {
            .init(kind: .location, text: "", locationReference: reference)
        }

        static func link(text: String, address: String) -> Self {
            .init(kind: .link, text: text, linkAddress: address)
        }

        private init(kind: Kind, text: String, checked: Bool? = nil,
                     locationReference: CloudFavoriteLocationReference? = nil, linkAddress: String? = nil) {
            id = UUID()
            self.kind = kind
            self.text = text
            self.checked = checked
            fileExtension = nil
            byteCount = nil
            originalName = nil
            self.locationReference = locationReference
            self.linkAddress = linkAddress
        }

        fileprivate init(id: UUID, media: MediaKind, fileExtension: String, byteCount: Int, originalName: String?) {
            self.id = id
            kind = switch media {
            case .photo: .photo
            case .video: .video
            case .pdf: .pdf
            }
            text = ""
            checked = nil
            self.fileExtension = fileExtension
            self.byteCount = byteCount
            self.originalName = originalName
            locationReference = nil
            linkAddress = nil
        }

        fileprivate var media: MediaKind? {
            switch kind {
            case .text, .todo, .divider, .location, .link: nil
            case .photo: .photo
            case .video: .video
            case .pdf: .pdf
            }
        }

        fileprivate var filename: String? {
            fileExtension.map { "\(id.uuidString.lowercased()).\($0)" }
        }
    }

    let id: UUID
    fileprivate(set) var revision: UUID
    fileprivate(set) var updated: Date
    var title: String
    var blocks: [Block]
    fileprivate let accountToken: String
}

@MainActor
struct NoteDraftStore {
    enum Issue: Error, Equatable { case unavailable, stale, corrupt, invalidDraft, limit, invalidMedia }

    /// Same-account local input for a future transport. This snapshot is
    /// not a receipt, and its URLs are not a persistent permission to upload.
    struct CloudUploadSnapshot: Equatable, Sendable {
        struct Attachment: Equatable, Sendable {
            let id: UUID
            let kind: NoteDraft.MediaKind
            let url: URL
            let fileExtension: String
            let byteCount: Int
            let originalName: String?
        }

        enum Block: Equatable, Sendable {
            case text(id: UUID, value: String)
            case todo(id: UUID, text: String, checked: Bool)
            case divider(id: UUID)
            case location(id: UUID, reference: CloudFavoriteLocationReference)
            case link(id: UUID, text: String, address: String)
            case media(Attachment)
        }

        let account: String
        let draftID: UUID
        let revision: UUID
        let title: String
        let blocks: [Block]
    }

    static let maxBlocks = 64
    static let maxTitleBytes = 256
    static let maxTextBytes = 64 * 1_024

    // Leave room below the ordinary upload cutoff for ciphertext padding.
    // These limits apply only to the local preflight, not to local editing.
    static let maxCloudAttachmentBytes = 24 * 1_024 * 1_024
    private static let maxCloudMediaBytes = 64 * 1_024 * 1_024
    private static let maxCloudAttachments = 16
    private static let maxDrafts = 50
    private static let maxManifestBytes = 4 * 1_024 * 1_024
    private static let maxAccountMedia = 512 * 1_024 * 1_024
    private static var transfers = Set<URL>()

    private struct Manifest: Codable {
        let format: Int
        let accountToken: String
        var drafts: [NoteDraft]
    }

    private struct Locations {
        let account: URL
        var manifest: URL { account.appendingPathComponent("drafts.json", isDirectory: false) }
        var media: URL { account.appendingPathComponent("media", isDirectory: true) }
    }

    private let account: String
    private let directory: URL?

    init(account: String, directory: URL? = nil) {
        self.account = account
        self.directory = directory
    }

    func list() throws -> [NoteDraft] {
        let (locations, manifest) = try read()
        cleanup(locations, keeping: manifest)
        return manifest.drafts.sorted { lhs, rhs in
            if lhs.updated == rhs.updated { return lhs.id.uuidString < rhs.id.uuidString }
            return lhs.updated > rhs.updated
        }
    }

    func load(_ id: UUID) throws -> NoteDraft? {
        try read().1.drafts.first { $0.id == id }
    }

    @discardableResult
    func create(title: String = "", blocks: [NoteDraft.Block] = []) throws -> NoteDraft {
        let (locations, current) = try read()
        var manifest = current
        guard blocks.allSatisfy({ $0.media == nil }) else { throw Issue.invalidDraft }
        let draft = NoteDraft(id: UUID(), revision: UUID(), updated: .now, title: title,
                              blocks: blocks, accountToken: manifest.accountToken)
        manifest.drafts.append(draft)
        try write(manifest, to: locations)
        cleanup(locations, keeping: manifest)
        return draft
    }

    @discardableResult
    func save(_ draft: NoteDraft) throws -> NoteDraft {
        let (locations, current) = try read()
        var manifest = current
        let index = try checkedIndex(draft, in: manifest)
        try Self.checkExistingMedia(draft, against: manifest.drafts[index])
        let previous = manifest.drafts[index]
        guard draft.title != previous.title || draft.blocks != previous.blocks else { return previous }
        let revised = touch(draft)
        manifest.drafts[index] = revised
        try write(manifest, to: locations)
        cleanup(locations, keeping: manifest)
        return revised
    }

    func delete(_ draft: NoteDraft) throws {
        let (locations, current) = try read()
        var manifest = current
        let index = try checkedIndex(draft, in: manifest)
        manifest.drafts.remove(at: index)
        try write(manifest, to: locations)
        cleanup(locations, keeping: manifest)
    }

    /// Copy only the selected file. Re-check the caller's current scene/account
    /// lease and the persisted revision after all asynchronous work.
    @discardableResult
    func insertMedia(
        into draft: NoteDraft,
        from url: URL,
        kind: NoteDraft.MediaKind,
        at index: Int? = nil,
        permitted: @MainActor () -> Bool = { true }
    ) async throws -> NoteDraft {
        try Task.checkCancellation()
        guard permitted() else { throw Issue.unavailable }
        let (locations, before) = try read()
        let previous = try checkedIndex(draft, in: before)
        try Self.checkExistingMedia(draft, against: before.drafts[previous])
        let index = index ?? draft.blocks.count
        guard draft.blocks.count < Self.maxBlocks, (0...draft.blocks.count).contains(index) else { throw Issue.limit }

        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, kind.extensions.contains(ext) else { throw Issue.invalidMedia }
        let originalName: String?
        if kind == .pdf {
            let name = url.lastPathComponent
            guard FavoriteNotePDF.validName(name) else { throw Issue.invalidMedia }
            originalName = name
        } else { originalName = nil }
        let id = UUID()
        let stage = locations.media.appendingPathComponent(".stage-\(id.uuidString.lowercased()).\(ext)")
        Self.transfers.insert(stage)
        defer {
            Self.transfers.remove(stage)
            try? FileManager.default.removeItem(at: stage)
        }
        let copy = Task.detached(priority: .userInitiated) {
            try await Self.copyMedia(from: url, to: stage, kind: kind, fileExtension: ext)
        }
        let count = try await withTaskCancellationHandler(operation: { try await copy.value }, onCancel: { copy.cancel() })
        try Task.checkCancellation()
        guard permitted() else { throw Issue.unavailable }

        let (_, current) = try read()
        var manifest = current
        let slot = try checkedIndex(draft, in: manifest)
        let block = NoteDraft.Block(id: id, media: kind, fileExtension: ext, byteCount: count, originalName: originalName)
        var revised = touch(draft)
        revised.blocks.insert(block, at: index)
        manifest.drafts[slot] = revised
        try Self.validate(manifest)
        guard let filename = block.filename else { throw Issue.invalidMedia }
        let destination = locations.media.appendingPathComponent(filename)
        try Task.checkCancellation()
        guard permitted() else { throw Issue.unavailable }
        try FileManager.default.moveItem(at: stage, to: destination)
        do {
            try write(manifest, to: locations)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        cleanup(locations, keeping: manifest)
        return revised
    }

    /// Returns a plain private file URL for local preview, never a CDN URL.
    func mediaURL(for block: NoteDraft.Block, in draft: NoteDraft) throws -> URL {
        let (locations, manifest) = try read()
        let index = try checkedIndex(draft, in: manifest)
        guard manifest.drafts[index].blocks.contains(block),
              let file = Self.checkedMediaURL(block, in: locations) else { throw Issue.invalidMedia }
        return file
    }

    /// Validate this revision once before preparing its bounded local previews.
    /// Missing attachments are omitted so the other blocks can still render.
    func mediaURLs(in draft: NoteDraft) throws -> [UUID: URL] {
        let (locations, manifest) = try read()
        let index = try checkedIndex(draft, in: manifest)
        return Dictionary(uniqueKeysWithValues: manifest.drafts[index].blocks.compactMap { block in
            Self.checkedMediaURL(block, in: locations).map { (block.id, $0) }
        })
    }

    /// Fail instead of omitting any asset from the confirmed ordered draft.
    /// Read-only: no transport, temporary file, or manifest update starts here.
    func cloudUploadSnapshot(_ draft: NoteDraft) throws -> CloudUploadSnapshot {
        let (locations, manifest) = try read(createIfMissing: false)
        let stored = manifest.drafts[try checkedIndex(draft, in: manifest)]
        // Equatable Strings compare canonical equivalents; compare the exact
        // text bytes too so preflight is bound to the persisted content.
        guard stored == draft, stored.title.utf8.elementsEqual(draft.title.utf8),
              zip(stored.blocks, draft.blocks).allSatisfy({ lhs, rhs in
                  lhs.text.utf8.elementsEqual(rhs.text.utf8) &&
                      (lhs.originalName ?? "").utf8.elementsEqual((rhs.originalName ?? "").utf8) &&
                      (lhs.linkAddress ?? "").utf8.elementsEqual((rhs.linkAddress ?? "").utf8)
              }) else { throw Issue.stale }

        var attachmentCount = 0
        var mediaBytes = 0
        var compatibilitySourceBytes = 0
        var hasContent = false
        var blocks: [CloudUploadSnapshot.Block] = []
        blocks.reserveCapacity(stored.blocks.count)
        for block in stored.blocks {
            guard let kind = block.media else {
                switch block.kind {
                case .text:
                    hasContent = hasContent || !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    blocks.append(.text(id: block.id, value: block.text))
                case .todo:
                    guard let checked = block.checked else { throw Issue.invalidDraft }
                    hasContent = true
                    blocks.append(.todo(id: block.id, text: block.text, checked: checked))
                case .divider:
                    hasContent = true
                    blocks.append(.divider(id: block.id))
                case .location:
                    guard let reference = block.locationReference, reference.valid else { throw Issue.invalidDraft }
                    attachmentCount += 1
                    guard attachmentCount <= Self.maxCloudAttachments else { throw Issue.limit }
                    hasContent = true
                    blocks.append(.location(id: block.id, reference: reference))
                case .link:
                    guard let address = block.linkAddress else { throw Issue.invalidDraft }
                    hasContent = true
                    blocks.append(.link(id: block.id, text: block.text, address: address))
                case .photo, .video, .pdf: throw Issue.invalidDraft
                }
                continue
            }
            guard let byteCount = block.byteCount, let fileExtension = block.fileExtension else {
                throw Issue.invalidMedia
            }
            attachmentCount += 1
            let format = CloudFavoriteNoteUploadAssetFormat(extension: fileExtension,
                kind: kind == .photo ? .image : kind == .video ? .video : .file)
            if let format, format.requiresCompatibilityCopy {
                compatibilitySourceBytes += byteCount
                guard format.isPermittedSourceSize(byteCount),
                      compatibilitySourceBytes <= CloudFavoriteNoteUploadAssetFormat.maxCompatibilitySourceBytes
                else { throw Issue.limit }
            } else {
                mediaBytes += byteCount
                guard byteCount <= Self.maxCloudAttachmentBytes, mediaBytes <= Self.maxCloudMediaBytes
                else { throw Issue.limit }
            }
            guard attachmentCount <= Self.maxCloudAttachments else { throw Issue.limit }
            guard let url = Self.checkedMediaURL(block, in: locations, requirePrivate: true) else {
                throw Issue.invalidMedia
            }
            hasContent = true
            blocks.append(.media(.init(id: block.id, kind: kind, url: url, fileExtension: fileExtension,
                                       byteCount: byteCount, originalName: block.originalName)))
        }
        guard hasContent else { throw Issue.invalidDraft }
        return .init(account: account, draftID: stored.id, revision: stored.revision,
                     title: stored.title, blocks: blocks)
    }

    private static func checkedMediaURL(_ block: NoteDraft.Block, in locations: Locations,
                                        requirePrivate: Bool = false) -> URL? {
        guard let filename = block.filename, let byteCount = block.byteCount else { return nil }
        let file = locations.media.appendingPathComponent(filename)
        return fileSize(file, requirePrivate: requirePrivate) == byteCount ? file : nil
    }

    private func touch(_ draft: NoteDraft) -> NoteDraft {
        var next = draft
        next.revision = UUID()
        next.updated = .now
        return next
    }

    private func checkedIndex(_ draft: NoteDraft, in manifest: Manifest) throws -> Int {
        guard draft.accountToken == manifest.accountToken,
              let index = manifest.drafts.firstIndex(where: { $0.id == draft.id }),
              draft.revision == manifest.drafts[index].revision else { throw Issue.stale }
        return index
    }

    private static func checkExistingMedia(_ draft: NoteDraft, against previous: NoteDraft) throws {
        let original = Set(previous.blocks.compactMap(\.filename))
        // A user can reorder/remove existing blocks but only insertMedia can
        // introduce a new disk object or change a media block.
        guard draft.blocks.allSatisfy({ block in
            block.media == nil || (block.filename.map(original.contains) == true && previous.blocks.contains(block))
        }) else { throw Issue.invalidDraft }
    }

    private func resolve(createIfMissing: Bool) throws -> (Locations, String) {
        guard !account.isEmpty, account.utf8.count <= 256,
              !account.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) ||
                                                      CharacterSet.controlCharacters.contains($0) })
        else { throw Issue.unavailable }
        let token = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        let base = try directory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                              appropriateFor: nil, create: createIfMissing)
        var root = base.appendingPathComponent("FavoriteNoteDrafts-v1", isDirectory: true)
        let locations = Locations(account: root.appendingPathComponent(token, isDirectory: true))
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        for path in [root, locations.account, locations.media] {
            if !FileManager.default.fileExists(atPath: path.path) {
                guard createIfMissing else { throw path == locations.media ? Issue.invalidMedia : Issue.stale }
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false, attributes: attributes)
            }
            let properties = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard properties.isDirectory == true, properties.isSymbolicLink == false else { throw Issue.unavailable }
        }
        #if os(iOS)
        if createIfMissing {
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try root.setResourceValues(properties)
        }
        #endif
        return (locations, token)
    }

    private func read(createIfMissing: Bool = true) throws -> (Locations, Manifest) {
        let (locations, token) = try resolve(createIfMissing: createIfMissing)
        let fd = Self.openFile(locations.manifest, flags: O_RDONLY)
        if fd < 0, errno == ENOENT {
            return (locations, Manifest(format: 1, accountToken: token, drafts: []))
        }
        guard fd >= 0 else { throw Issue.corrupt }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let size = Self.regularSize(fd), (1...Self.maxManifestBytes).contains(size),
              let bytes = try handle.read(upToCount: Self.maxManifestBytes + 1), bytes.count == size,
              let value = try? JSONDecoder().decode(Manifest.self, from: bytes),
              value.format == 1, value.accountToken == token else { throw Issue.corrupt }
        do { try Self.validate(value) } catch { throw Issue.corrupt }
        return (locations, value)
    }

    private func write(_ manifest: Manifest, to locations: Locations) throws {
        try Self.validate(manifest)
        let bytes = try JSONEncoder().encode(manifest)
        guard bytes.count <= Self.maxManifestBytes else { throw Issue.limit }
        #if os(iOS)
        try bytes.write(to: locations.manifest, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: locations.manifest, options: .atomic)
        #endif
    }

    private static func validate(_ manifest: Manifest) throws {
        guard manifest.drafts.count <= maxDrafts else { throw Issue.limit }
        var noteIDs = Set<UUID>()
        var blockIDs = Set<UUID>()
        var mediaBytes = 0
        for draft in manifest.drafts {
            guard draft.accountToken == manifest.accountToken, noteIDs.insert(draft.id).inserted,
                  draft.updated.timeIntervalSinceReferenceDate.isFinite,
                  validText(draft.title, limit: maxTitleBytes),
                  draft.blocks.count <= maxBlocks else { throw Issue.invalidDraft }
            var textBytes = 0
            for block in draft.blocks {
                guard blockIDs.insert(block.id).inserted else { throw Issue.invalidDraft }
                if let media = block.media {
                    guard block.text.isEmpty, block.checked == nil, block.locationReference == nil, block.linkAddress == nil,
                          let ext = block.fileExtension, media.extensions.contains(ext),
                          let size = block.byteCount, (1...media.maxBytes).contains(size) else { throw Issue.invalidMedia }
                    if media == .pdf {
                        guard size >= FavoriteNotePDF.minBytes, let name = block.originalName,
                              FavoriteNotePDF.validName(name) else { throw Issue.invalidMedia }
                    } else {
                        guard block.originalName == nil else { throw Issue.invalidMedia }
                    }
                    mediaBytes += size
                    guard mediaBytes <= maxAccountMedia else { throw Issue.limit }
                } else {
                    guard block.byteCount == nil, block.fileExtension == nil, block.originalName == nil,
                          block.kind == .location || block.locationReference == nil,
                          block.kind == .link || block.linkAddress == nil else { throw Issue.invalidDraft }
                    switch block.kind {
                    case .text:
                        guard block.checked == nil, validText(block.text, limit: maxTextBytes)
                        else { throw Issue.invalidDraft }
                    case .todo:
                        guard block.checked != nil, FavoriteNoteStructure.validTodo(block.text)
                        else { throw Issue.invalidDraft }
                    case .divider:
                        guard block.checked == nil, block.text.isEmpty else { throw Issue.invalidDraft }
                    case .location:
                        guard block.checked == nil, block.text.isEmpty, block.locationReference?.valid == true
                        else { throw Issue.invalidDraft }
                    case .link:
                        guard block.checked == nil, FavoriteNoteWebLink.validLabel(block.text),
                              let address = block.linkAddress, FavoriteNoteWebLink.address(address) != nil
                        else { throw Issue.invalidDraft }
                    case .photo, .video, .pdf: throw Issue.invalidDraft
                    }
                    textBytes += block.text.utf8.count
                    guard textBytes <= maxTextBytes else { throw Issue.limit }
                }
            }
        }
    }

    private static func validText(_ text: String, limit: Int) -> Bool {
        text.utf8.count <= limit && !text.unicodeScalars.contains(where: {
            $0.value < 32 && ![9, 10, 13].contains($0.value)
        })
    }

    private func cleanup(_ locations: Locations, keeping manifest: Manifest) {
        let used = Set(manifest.drafts.flatMap { $0.blocks.compactMap(\.filename) })
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: locations.media, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let ext = file.pathExtension
            let basename = file.deletingPathExtension().lastPathComponent
            let id = basename.hasPrefix(".stage-") ? String(basename.dropFirst(7)) : basename
            guard !used.contains(file.lastPathComponent), !Self.transfers.contains(file),
                  NoteDraft.MediaKind.photo.extensions.contains(ext) || NoteDraft.MediaKind.video.extensions.contains(ext) ||
                      NoteDraft.MediaKind.pdf.extensions.contains(ext),
                  let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
                  Self.fileSize(file) != nil else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private nonisolated static func openFile(_ url: URL, flags: Int32) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        }
    }

    private nonisolated static func regularSize(_ fd: Int32, requireSingleLink: Bool = true,
                                                 requirePrivate: Bool = false) -> Int? {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (!requireSingleLink || info.st_nlink == 1),
              (!requirePrivate || info.st_mode & 0o077 == 0) else { return nil }
        return Int(exactly: info.st_size)
    }

    private nonisolated static func fileSize(_ url: URL, requirePrivate: Bool = false) -> Int? {
        let fd = openFile(url, flags: O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        return regularSize(fd, requirePrivate: requirePrivate)
    }

    private nonisolated static func copyMedia(from source: URL, to stage: URL, kind: NoteDraft.MediaKind,
                                              fileExtension: String) async throws -> Int {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let input = openFile(source, flags: O_RDONLY)
        guard input >= 0 else { throw Issue.invalidMedia }
        let read = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? read.close() }
        guard let size = regularSize(input, requireSingleLink: false), size > 0 else { throw Issue.invalidMedia }
        guard size <= kind.maxBytes else { throw Issue.limit }
        var before = stat()
        if kind == .pdf {
            guard size >= FavoriteNotePDF.minBytes, fstat(input, &before) == 0,
                  before.st_size == size else { throw Issue.invalidMedia }
        }
        let output = openFile(stage, flags: O_WRONLY | O_CREAT | O_EXCL)
        guard output >= 0 else { throw Issue.unavailable }
        let write = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? write.close() }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: stage.path)
        #endif
        var copied = 0
        var first = Data()
        while copied < size {
            try Task.checkCancellation()
            guard let bytes = try read.read(upToCount: min(256 * 1_024, size - copied)), !bytes.isEmpty
            else { throw Issue.invalidMedia }
            if copied == 0 { first = Data(bytes.prefix(1_024)) }
            try write.write(contentsOf: bytes)
            copied += bytes.count
        }
        guard try read.read(upToCount: 1)?.isEmpty != false,
              regularSize(input, requireSingleLink: false) == size, regularSize(output) == size
        else { throw Issue.invalidMedia }
        try write.synchronize()
        try Task.checkCancellation()
        switch kind {
        case .photo: try validatePhoto(stage, fileExtension: fileExtension)
        case .video: try await validateVideo(stage, first: first, fileExtension: fileExtension)
        case .pdf:
            var last = stat()
            guard fstat(input, &last) == 0, before.st_size == last.st_size,
                  before.st_mtimespec.tv_sec == last.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == last.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == last.st_ctimespec.tv_sec,
                  before.st_ctimespec.tv_nsec == last.st_ctimespec.tv_nsec else { throw Issue.invalidMedia }
            try validatePDF(stage, first: first, size: size)
        }
        try Task.checkCancellation()
        return copied
    }

    /// Inspect only the PDF envelope. No PDF framework ever opens or renders
    /// this file, and trailing ASCII whitespace is scanned with bounded I/O.
    private nonisolated static func validatePDF(_ url: URL, first: Data, size: Int) throws {
        guard FavoriteNotePDF.validHeader(first) else { throw Issue.invalidMedia }
        let fd = openFile(url, flags: O_RDONLY)
        guard fd >= 0 else { throw Issue.invalidMedia }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard regularSize(fd, requirePrivate: true) == size else { throw Issue.invalidMedia }
        var end = size
        let marker = FavoriteNotePDF.endMarker
        while end > 0 {
            try Task.checkCancellation()
            let start = max(0, end - 64 * 1_024)
            try file.seek(toOffset: UInt64(start))
            guard let bytes = try file.read(upToCount: end - start), bytes.count == end - start
            else { throw Issue.invalidMedia }
            if let last = bytes.lastIndex(where: { !FavoriteNotePDF.isASCIIWhitespace($0) }) {
                let offset = start + bytes.distance(from: bytes.startIndex, to: last) + 1 - marker.count
                guard offset >= 0 else { throw Issue.invalidMedia }
                try file.seek(toOffset: UInt64(offset))
                guard let actual = try file.read(upToCount: marker.count), actual.elementsEqual(marker)
                else { throw Issue.invalidMedia }
                return
            }
            end = start
        }
        throw Issue.invalidMedia
    }

    private nonisolated static func validatePhoto(_ url: URL, fileExtension: String) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...12_000).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...12_000).contains(height),
              width * height <= 80_000_000 else { throw Issue.invalidMedia }
        let expected: UTType
        switch fileExtension {
        case "jpg", "jpeg": expected = .jpeg
        case "png": expected = .png
        case "heic": expected = .heic
        case "heif": expected = .heif
        default: throw Issue.invalidMedia
        }
        guard UTType(type as String)?.conforms(to: expected) == true,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw Issue.invalidMedia }
    }

    private nonisolated static func validateVideo(_ url: URL, first: Data, fileExtension: String) async throws {
        // Require a modern ISO base media / QuickTime signature before
        // AVFoundation opens the bounded private copy.
        let bytes = Array(first)
        guard bytes.count >= 16, String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" else { throw Issue.invalidMedia }
        let length = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (16...bytes.count).contains(length), (length - 16).isMultiple(of: 4) else { throw Issue.invalidMedia }
        let major = String(bytes: bytes[8..<12], encoding: .ascii)
        let compatibles = stride(from: 16, to: length, by: 4).compactMap { String(bytes: bytes[$0..<($0 + 4)], encoding: .ascii) }
        let mp4 = Set(["isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "hvc1", "M4V ", "MSNV"])
        if fileExtension == "mov" {
            guard major == "qt  " else { throw Issue.invalidMedia }
        } else {
            let brands = [major].compactMap { $0 } + compatibles
            guard major != "qt  ", brands.contains(where: mp4.contains) else { throw Issue.invalidMedia }
        }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .video)).isEmpty
        else { throw Issue.invalidMedia }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw Issue.invalidMedia }
    }
}
