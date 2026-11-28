import CryptoKit
import Foundation

enum StickerPackDownloadStatus: String, Decodable, Equatable {
    case ready, rejected
    case notSubmitted = "not_submitted"
    case needsReview = "needs_review"
    case resumeAvailable = "resume_available"

    var downloadDiagnostic: DownloadDiagnostic? {
        switch self {
        case .ready: nil
        case .rejected: .init(.stickerPack, .request, .requestRejected)
        case .notSubmitted: .init(.stickerPack, .prepare, .unavailable)
        case .needsReview, .resumeAvailable: .init(.stickerPack, .request, .unavailable)
        }
    }

    var title: String {
        switch self {
        case .ready: String(localized: "整包已校验并保存")
        case .rejected: String(localized: "服务端拒绝了此次下载")
        case .notSubmitted: String(localized: "未提交下载。请刷新表情包详情后再试。")
        case .needsReview: String(localized: "结果待确认；不会重新领取同一操作。")
        case .resumeAvailable: String(localized: "下载未完成。可检查网络或清理其他表情包缓存后继续，不会重新领取。")
        }
    }
}

enum StickerPackCacheError: Error { case damaged, tooLarge, full }

/// Parsed manifest and byte ranges into the single verified bundle. Do not
/// unpack any ZIP or write any filename advertised by the service.
struct StickerPackBundle: Sendable {
    static let maxBytes = 24 * 1024 * 1024
    static let maxHeader = 512 * 1024

    struct Entry: Identifiable, Sendable {
        let id: String
        let caption: String
        fileprivate let original: Range<Int>
        fileprivate let thumbnail: Range<Int>
    }

    private struct Header: Decodable {
        struct Member: Decodable {
            let id: String
            let originalLen: Int
            let thumbnailLen: Int
            let caption: String
        }
        let account: String
        let pack: String
        let operation: String
        let status: StickerPackDownloadStatus
        let iconLen: Int
        let payloadSha256: String
        let items: [Member]
    }

    let account: String
    let pack: String
    let operation: String
    let status: StickerPackDownloadStatus
    let entries: [Entry]
    let icon: Range<Int>
    fileprivate let wire: Data

    static func parse(_ bytes: Data, account: String, pack: String) throws -> Self {
        guard StickerLibraryEdit.validArchivePack(pack), !account.isEmpty, bytes.count > 8,
              bytes.count <= maxBytes, bytes.prefix(4).elementsEqual("XMP1".utf8)
        else { throw StickerPackCacheError.damaged }
        let headBytes = Array(bytes.prefix(8).suffix(4))
        let length = Int(headBytes[0]) | Int(headBytes[1]) << 8 | Int(headBytes[2]) << 16 | Int(headBytes[3]) << 24
        guard (1...maxHeader).contains(length), length <= bytes.count - 8 else { throw StickerPackCacheError.damaged }
        let headRange = 8..<(8 + length)
        let header = try JSONDecoder().decode(Header.self, from: part(bytes, headRange))
        let payload = (8 + length)..<bytes.count
        guard header.account == account, header.pack == pack, TextDelivery.protocolID(for: header.operation) != 0,
              header.payloadSha256 == sha(part(bytes, payload)) else { throw StickerPackCacheError.damaged }
        var position = payload.lowerBound
        func take(_ size: Int) throws -> Range<Int> {
            guard (1...(4 * 1024 * 1024)).contains(size), size <= bytes.count - position else {
                throw StickerPackCacheError.damaged
            }
            let start = position
            position += size
            return start..<position
        }
        if header.status != .ready {
            guard header.iconLen == 0, header.items.isEmpty, payload.isEmpty else { throw StickerPackCacheError.damaged }
            return .init(account: account, pack: pack, operation: header.operation, status: header.status, entries: [], icon: position..<position, wire: bytes)
        }
        guard (1...500).contains(header.items.count) else { throw StickerPackCacheError.damaged }
        let icon = try take(header.iconLen)
        var seen = Set<String>()
        var entries: [Entry] = []
        for item in header.items {
            guard AttachedSticker.validDigest(item.id), seen.insert(item.id).inserted, item.caption.utf8.count <= 320,
                  item.caption.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw StickerPackCacheError.damaged }
            let original = try take(item.originalLen)
            let preview = try take(item.thumbnailLen)
            guard AttachedSticker.identity(part(bytes, original)) == item.id else { throw StickerPackCacheError.damaged }
            entries.append(.init(id: item.id, caption: item.caption, original: original, thumbnail: preview))
        }
        guard position == bytes.count else { throw StickerPackCacheError.damaged }
        return .init(account: account, pack: pack, operation: header.operation, status: .ready, entries: entries, icon: icon, wire: bytes)
    }

    func iconBytes() -> Data { Self.part(wire, icon) }
    func thumbnail(_ entry: Entry) -> Data { Self.part(wire, entry.thumbnail) }
    func original(_ entry: Entry) -> Data { Self.part(wire, entry.original) }

    func export(name: String, signal: OpaquePointer) throws -> StickerPackExport {
        struct Request: Encodable {
            let account: String
            let pack: String
            let operation: String
            let name: String
        }
        try Task.checkCancellation()
        guard status == .ready, !entries.isEmpty, name.utf8.count <= 512 else { throw StickerPackCacheError.damaged }
        let control = try JSONEncoder().encode(Request(account: account, pack: pack, operation: operation, name: name))
        let file = try AttachmentStaging(name: "XiaoeMei-stickers.zip", boundary: .atMost(64 * 1024 * 1024), readable: true)
        let reply = control.withUnsafeBytes { input in
            wire.withUnsafeBytes { source in
                xm_export_sticker_pack(input.bindMemory(to: UInt8.self).baseAddress, input.count,
                    source.bindMemory(to: UInt8.self).baseAddress, source.count, file.descriptor, signal)
            }
        }
        defer { xm_session_reply_free(reply) }
        try Task.checkCancellation()
        guard let bytes = reply.bytes, (1...4096).contains(reply.len),
              let receipt = try? JSONDecoder().decode(StickerPackExport.Receipt.self, from: Data(bytes: bytes, count: reply.len)),
              receipt.total == entries.count, (1...entries.count).contains(receipt.exported),
              file.ready(at: file.url, confirmedBytes: receipt.byteCount) else { throw StickerPackCacheError.damaged }
        return .init(file: file, receipt: receipt)
    }

    fileprivate static func sha(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func part(_ data: Data, _ range: Range<Int>) -> Data {
        data[(data.startIndex + range.lowerBound)..<(data.startIndex + range.upperBound)]
    }
}

struct StickerPackExport: Identifiable, Sendable {
    struct Receipt: Decodable, Sendable {
        let byteCount: UInt64
        let exported: Int
        let total: Int
    }

    let file: AttachmentStaging
    let receipt: Receipt
    var id: UUID { file.id }
    var ready: Bool { file.ready(at: file.url, confirmedBytes: receipt.byteCount) }
}

/// App-private cache. Each file is atomically replaced and separately scoped
/// by the account and the product identity. No automatic removal of packs.
struct StickerPackCache: Sendable {
    static let accountBudget = 96 * 1024 * 1024
    let root: URL
    let account: String

    static func appCache(account: String) throws -> Self {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: false)
        let key = StickerPackBundle.sha(Data(account.utf8))
        return .init(root: base.appendingPathComponent("XiaoeMeiStickerPacks", isDirectory: true)
            .appendingPathComponent(key, isDirectory: true), account: account)
    }

    private func target(_ pack: String) throws -> URL {
        guard StickerLibraryEdit.validArchivePack(pack) else { throw StickerPackCacheError.damaged }
        let key = StickerPackBundle.sha(Data(pack.utf8))
        return root.appendingPathComponent(key).appendingPathExtension("xmpack")
    }

    func load(_ pack: String) throws -> StickerPackBundle? {
        let url = try target(pack)
        do {
            let props = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard props.isRegularFile == true, props.isSymbolicLink != true,
                  let size = props.fileSize, (1...StickerPackBundle.maxBytes).contains(size)
            else { throw StickerPackCacheError.damaged }
            let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            let result = try StickerPackBundle.parse(bytes, account: account, pack: pack)
            guard result.status == .ready else { throw StickerPackCacheError.damaged }
            return result
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    func install(_ bundle: StickerPackBundle) throws {
        guard bundle.account == account, bundle.status == .ready else { throw StickerPackCacheError.damaged }
        let path = try target(bundle.pack)
        #if os(iOS)
        let attrs: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #else
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #endif
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: attrs)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        var bytes = bundle.wire.count
        for file in files where file.pathExtension == "xmpack" && file != path {
            let values = try file.resourceValues(forKeys: keys)
            if values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize {
                guard size <= Self.accountBudget - bytes else { throw StickerPackCacheError.full }
                bytes += size
            }
        }
        #if os(iOS)
        try bundle.wire.write(to: path, options: [.atomic, .completeFileProtection])
        #else
        try bundle.wire.write(to: path, options: .atomic)
        #endif
    }

    struct Usage: Equatable {
        let count: Int
        let bytes: Int64
        let protectedCount: Int
    }

    func usage(keeping packs: [String]) throws -> Usage {
        let protected = try Set(packs.map { try target($0).lastPathComponent })
        let files = try ownedFiles()
        return .init(count: files.count, bytes: files.reduce(0) { $0 + $1.bytes },
                     protectedCount: files.filter { protected.contains($0.url.lastPathComponent) }.count)
    }

    /// Pending archives are kept because their verified copy can still be
    /// needed to reconcile the archive journal after a disconnect.
    func clearDownloadedPacks(keeping packs: [String]) throws -> Int {
        let protected = try Set(packs.map { try target($0).lastPathComponent })
        let files = try ownedFiles().filter { !protected.contains($0.url.lastPathComponent) }
        var removed = 0
        for file in files {
            do {
                try FileManager.default.removeItem(at: file.url)
                removed += 1
            } catch let error as CocoaError where Self.isMissing(error) {
                continue
            }
        }
        return removed
    }

    private func ownedFiles() throws -> [(url: URL, bytes: Int64)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files: [URL]
        do {
            let directory = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard directory.isDirectory == true, directory.isSymbolicLink != true
            else { throw StickerPackCacheError.damaged }
            files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
        } catch let error as CocoaError where Self.isMissing(error) {
            return []
        }
        return try files.compactMap { url in
            let digest = url.deletingPathExtension().lastPathComponent.utf8
            guard url.pathExtension == "xmpack", digest.count == 64,
                  digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let bytes = values.fileSize, bytes >= 0 else { return nil }
                return (url, Int64(bytes))
            } catch let error as CocoaError where Self.isMissing(error) {
                return nil
            }
        }
    }

    private static func isMissing(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    func remove(_ pack: String) throws {
        let path = try target(pack)
        do {
            let values = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw StickerPackCacheError.damaged }
            try FileManager.default.removeItem(at: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
    }
}
