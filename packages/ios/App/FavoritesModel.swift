import CryptoKit
import Foundation
import Observation

enum FavoriteKind: String, CaseIterable, Codable, Identifiable {
    case text, image, video, link, file, voice, location, chatRecord, note, channels

    var id: Self { self }
    var title: String {
        switch self {
        case .text: "文字"
        case .image: "图片"
        case .video: "视频"
        case .link: "链接"
        case .file: "文件"
        case .voice: "语音"
        case .location: "位置"
        case .chatRecord: "聊天记录"
        case .note: "笔记"
        case .channels: "视频号"
        }
    }
    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .image: "photo"
        case .video: "film"
        case .link: "link"
        case .file: "doc"
        case .voice: "waveform"
        case .location: "mappin"
        case .chatRecord: "bubble.left.and.bubble.right"
        case .note: "note.text"
        case .channels: "play.rectangle"
        }
    }
}

struct FavoriteSource: Codable, Equatable, Hashable {
    let thread: String
    let message: String
}

struct FavoriteContent: Codable, Equatable {
    let kind: FavoriteKind
    let title: String
    let text: String
    let source: FavoriteSource?

    // Source entries never host-proxy, download, or contain attachment credentials.
    var referenceOnly: Bool {
        switch kind {
        case .image, .video, .file, .voice, .location, .chatRecord, .channels: true
        case .text, .link, .note: false
        }
    }

    var valid: Bool {
        if let source {
            guard Self.validIdentifier(source.thread), Self.validIdentifier(source.message),
                  kind != .note else { return false }
        } else {
            guard [.note, .text, .link].contains(kind) else { return false }
        }
        return Self.validText(title, max: 1024, empty: true) &&
            Self.validText(text, max: 32 * 1024, empty: referenceOnly) &&
            (kind != .link || Self.webAddress(text) != nil)
    }

    static func webAddress(_ text: String) -> URL? {
        guard text.utf8.count <= 8192,
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
              let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, let url = parts.url else { return nil }
        return url
    }

    static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 &&
            !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
                CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    static func validText(_ value: String, max: Int, empty: Bool) -> Bool {
        value.utf8.count <= max &&
            (empty || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) &&
            !value.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) && ![9, 10, 13, 0x200C, 0x200D].contains($0.value)
            }
    }
}

struct FavoriteItem: Codable, Equatable, Identifiable {
    let id: UUID
    let created: Date
    var revision: UUID
    var content: FavoriteContent
    var tags: [String]
    var pinned: Bool

    var label: String { content.title.isEmpty ? content.kind.title : content.title }
}

@MainActor
@Observable
final class FavoritesLibrary {
    enum Issue: Error, Equatable { case unavailable, invalid, limit, stale }
    struct Target: Equatable, Hashable {
        let id: UUID
        let revision: UUID
        init(_ item: FavoriteItem) { id = item.id; revision = item.revision }
    }
    private struct Snapshot: Codable {
        let format: Int
        let account: String
        let items: [FavoriteItem]
    }

    private static let capacity = 1000
    private static let maxBytes = 4 * 1024 * 1024
    private let account: String
    private let testDirectory: URL?
    private(set) var revision = UUID()

    init(account: String, directory: URL? = nil) {
        self.account = account
        testDirectory = directory
    }

    func items() throws -> [FavoriteItem] {
        let url = try location()
        let data: Data
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard let size, size > 0, size <= Self.maxBytes else { throw Issue.unavailable }
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        guard data.count <= Self.maxBytes else { throw Issue.unavailable }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.format == 1, snapshot.account == account, snapshot.items.count <= Self.capacity,
              Set(snapshot.items.map(\.id)).count == snapshot.items.count,
              Set(snapshot.items.compactMap(\.content.source)).count == snapshot.items.compactMap(\.content.source).count,
              snapshot.items.allSatisfy({ item in
                item.content.valid && item.created.timeIntervalSince1970.isFinite &&
                    Self.cleanTags(item.tags) == item.tags
              }) else { throw Issue.unavailable }
        return snapshot.items
    }

    @discardableResult
    func add(_ content: FavoriteContent) throws -> Bool {
        guard content.valid else { throw Issue.invalid }
        var next = try items()
        if let source = content.source, next.contains(where: { $0.content.source == source }) { return false }
        guard next.count < Self.capacity else { throw Issue.limit }
        next.append(FavoriteItem(id: UUID(), created: .now, revision: UUID(), content: content, tags: [], pinned: false))
        try save(next)
        return true
    }

    func editNote(_ target: Target, title: String, text: String) throws {
        try mutate([target]) { item in
            guard item.content.kind == .note else { throw Issue.invalid }
            let content = FavoriteContent(kind: .note, title: title, text: text, source: nil)
            guard content.valid else { throw Issue.invalid }
            item.content = content
        }
    }

    func setTags(_ targets: Set<Target>, tags: [String], merging: Bool = false) throws {
        guard let normalized = Self.cleanTags(tags) else { throw Issue.invalid }
        try mutate(targets) { item in
            guard let result = Self.cleanTags(merging ? item.tags + normalized : normalized) else { throw Issue.limit }
            item.tags = result
        }
    }

    func renameTag(_ before: String, to after: String, targets: Set<Target>) throws {
        guard let replacement = Self.cleanTags([after])?.first else { throw Issue.invalid }
        try mutate(targets) { item in
            guard item.tags.contains(before),
                  let result = Self.cleanTags(item.tags.map { $0 == before ? replacement : $0 }) else { throw Issue.stale }
            item.tags = result
        }
    }

    func togglePinned(_ target: Target) throws {
        try mutate([target]) { $0.pinned.toggle() }
    }

    func remove(_ targets: Set<Target>) throws {
        let current = try items()
        let ids = try Self.checkedIDs(targets, items: current)
        try save(current.filter { !ids.contains($0.id) })
    }

    private func mutate(_ targets: Set<Target>, apply: (inout FavoriteItem) throws -> Void) throws {
        var next = try items()
        let ids = try Self.checkedIDs(targets, items: next)
        for index in next.indices where ids.contains(next[index].id) {
            try apply(&next[index])
            next[index].revision = UUID()
        }
        try save(next)
    }

    private static func checkedIDs(_ targets: Set<Target>, items: [FavoriteItem]) throws -> Set<UUID> {
        let ids = Set(targets.map(\.id))
        guard !ids.isEmpty, ids.count == targets.count,
              Set(items.filter { ids.contains($0.id) }.map(Target.init)) == targets else { throw Issue.stale }
        return ids
    }

    static func filtered(_ items: [FavoriteItem], kind: FavoriteKind?, tag: String?, query: String) -> [FavoriteItem] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter {
            (kind == nil || $0.content.kind == kind) && (tag.map($0.tags.contains) ?? true) &&
                (query.isEmpty || ([$0.content.title, $0.content.text] + $0.tags).contains {
                    $0.localizedStandardContains(query)
                })
        }.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.created != $1.created { return $0.created > $1.created }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    static func cleanTags(_ inputs: [String]) -> [String]? {
        var seen = Set<String>(), tags = [String]()
        for input in inputs {
            let label = input.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            if label.isEmpty { continue }
            guard FavoriteContent.validText(label, max: 80, empty: false),
                  !label.contains(where: { ",，\n\r".contains($0) }) else { return nil }
            if seen.insert(label).inserted { tags.append(label) }
        }
        return tags.count <= 12 ? tags : nil
    }

    private func save(_ items: [FavoriteItem]) throws {
        let bytes = try JSONEncoder().encode(Snapshot(format: 1, account: account, items: items))
        guard bytes.count <= Self.maxBytes else { throw Issue.limit }
        let path = try location()
        #if os(iOS)
        try bytes.write(to: path, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: path, options: .atomic)
        #endif
        revision = UUID()
    }

    private func location() throws -> URL {
        guard FavoriteContent.validIdentifier(account) else { throw Issue.unavailable }
        let folder: URL
        if let testDirectory {
            folder = testDirectory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } else {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let path = base.appendingPathComponent("LocalFavorites-v1", isDirectory: true)
            #if os(iOS)
            var scoped = path
            try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700,
                                                                  .protectionKey: FileProtectionType.complete])
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try scoped.setResourceValues(properties)
            folder = scoped
            #else
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            folder = path
            #endif
        }
        let token = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(token + ".json", isDirectory: false)
    }
}

/// Bounded visible search rows from the authenticated synced Favorite
/// metadata, not its remote note body or attachments.
struct CloudFavoriteNoteSearchProjection: Codable, Equatable {
    static let maxRows = 12
    static let maxTextBytes = 512
    // Extra bytes for ,"noteSearch":{"rows":[],"complete":false}, plus
    // delimiters and UTF-8 content. The permitted JSON escapes add at
    // most one byte per input byte; true is one byte shorter than false.
    fileprivate static let cacheFieldBytes = 14 // ,"noteSearch":
    fileprivate static let maxCacheBytes = cacheFieldBytes + 28 + 3 * maxRows + 2 * maxTextBytes

    let rows: [String]
    let complete: Bool

    var valid: Bool {
        guard rows.count <= Self.maxRows else { return false }
        var remaining = Self.maxTextBytes
        for row in rows {
            let count = row.utf8.count
            guard count <= remaining, CloudFavoriteTagIndex.validMetadataText(row),
                  FavoriteContent.validText(row, max: remaining, empty: false),
                  !row.unicodeScalars.contains(where: { $0.value == 0xfffe || $0.value == 0xffff })
            else { return false }
            remaining -= count
        }
        return true
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.complete == rhs.complete && lhs.rows.count == rhs.rows.count &&
            zip(lhs.rows, rhs.rows).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
    }
}

struct CloudFavorite: Codable, Equatable, Identifiable {
    let id: UInt32
    let sequence: UInt32
    let type: Int32
    let updated: UInt32
    let deleted: Bool
    let title: String
    let preview: String
    // Nil is unknown/unreadable, not the same as a verified empty tag list.
    var tags: [String]? = nil
    var tagIndexed: Bool? = nil
    // The date comes from the authenticated Favorite's source. Fallback is
    // admitted only when the same version has a recognized absent/zero
    // creation time; a pre-upgrade or ambiguous record remains undated.
    var createdAt: UInt32? = nil
    var creationIndexed: Bool? = nil
    var dateFallsBackToUpdate: Bool? = nil
    var noteSearch: CloudFavoriteNoteSearchProjection? = nil
    /// True only for an explicit deletion in the authenticated sync delta;
    /// an empty or deleted detail response cannot set this marker.
    var syncDeletion: Bool? = nil

    var favoriteDate: UInt32? {
        guard creationIndexed == true else { return nil }
        if let createdAt, createdAt > 0 { return createdAt }
        return dateFallsBackToUpdate == true && updated > 0 ? updated : nil
    }

    var locationCopyReference: CloudFavoriteLocationReference? {
        guard type == 6, !deleted, id > 0, sequence > 0 else { return nil }
        return .init(id: id, sequence: sequence)
    }

    var kind: FavoriteKind? {
        switch type {
        case 1: .text
        case 2: .image
        case 3: .voice
        case 4, 16: .video
        case 5: .link
        case 6: .location
        case 8: .file
        case 14: .chatRecord
        case 18: .note
        case 20: .channels
        default: nil
        }
    }

    var typeTitle: String {
        if let kind { return kind.title }
        switch type {
        case 7: return "音乐"
        case 9: return "图书"
        case 10, 11: return "商品"
        case 13: return "联系人"
        case 15: return "电视"
        case 17: return "名片"
        case 19: return "小程序"
        case 21: return "音乐视频"
        case 24: return "轻应用"
        case 32, 33: return "听一听"
        default: return "其他收藏"
        }
    }

    var valid: Bool {
        id > 0 && (deleted ? title.isEmpty && preview.isEmpty && tags == nil && tagIndexed == nil &&
                   createdAt == nil && creationIndexed == nil && dateFallsBackToUpdate == nil : type > 0) &&
            title.utf8.count <= 256 && preview.utf8.count <= 1024 && tagIndexed != false &&
            (sequence > 0 || creationIndexed == nil) &&
            (tags.map { tagIndexed == true && CloudFavoriteTagIndex.validTags($0) } ?? true) &&
            Self.validDateProjection(inspected: creationIndexed, createdAt: createdAt, fallback: dateFallsBackToUpdate) &&
            (noteSearch == nil || admittedNoteSearch != nil) &&
            (syncDeletion.map { $0 && deleted && sequence > 0 } ?? true)
    }

    private var admittedNoteSearch: CloudFavoriteNoteSearchProjection? {
        guard !deleted, type == 18, sequence > 0, let noteSearch, noteSearch.valid else { return nil }
        return noteSearch
    }

    fileprivate static func validDateProjection(inspected: Bool?, createdAt: UInt32?, fallback: Bool?) -> Bool {
        inspected != false && fallback != false &&
            (createdAt.map { $0 > 0 && inspected == true && fallback == nil } ?? true) &&
            (fallback == nil || inspected == true)
    }

    fileprivate mutating func mergeDateProjection(inspected: Bool?, createdAt incoming: UInt32?,
                                                   fallback: Bool?) -> Bool {
        guard Self.validDateProjection(inspected: inspected, createdAt: incoming, fallback: fallback) else { return false }
        if let createdAt, let incoming, createdAt != incoming { return false }
        createdAt = createdAt ?? incoming
        creationIndexed = (creationIndexed == true || inspected == true) ? true : nil
        dateFallsBackToUpdate = createdAt == nil &&
            (dateFallsBackToUpdate == true || fallback == true) ? true : nil
        return true
    }

    fileprivate mutating func mergeNoteSearchProjection(_ incoming: CloudFavoriteNoteSearchProjection?) -> Bool {
        guard let incoming else { return true }
        guard !deleted, type == 18, sequence > 0, incoming.valid, noteSearch == nil || noteSearch == incoming
        else { return false }
        noteSearch = incoming
        return true
    }

    func matchesSearch(_ term: String, exactTag: String? = nil) -> Bool {
        guard exactTag.map({ tags?.contains($0) == true }) ?? true else { return false }
        return term.isEmpty || [title, preview, typeTitle].contains { $0.localizedStandardContains(term) } ||
            tags?.contains { $0.localizedStandardContains(term) } == true ||
            admittedNoteSearch?.rows.contains { $0.localizedStandardContains(term) } == true
    }

    /// Keep a compact set of recent known labels. Search still sees every
    /// indexed label, not only this bounded picker.
    static func tagChoices(in favorites: [Self]) -> (labels: [String], more: Bool) {
        let limit = 24
        var labels = Set<String>()
        for item in favorites where !item.deleted {
            for tag in item.tags ?? [] where !labels.contains(tag) {
                if labels.count == limit { return (sortedTagLabels(labels), true) }
                labels.insert(tag)
            }
        }
        return (sortedTagLabels(labels), false)
    }

    private static func sortedTagLabels(_ labels: Set<String>) -> [String] {
        labels.sorted { a, b in
            let comparison = a.localizedStandardCompare(b)
            return comparison == .orderedSame ? a < b : comparison == .orderedAscending
        }
    }

    /// Accept same-version enrichment of old cache entries, but not a
    /// conflicting title, summary, tombstone or already authoritative metadata.
    func mergingTagProjection(from incoming: Self) -> Self? {
        guard id == incoming.id, sequence == incoming.sequence, type == incoming.type,
              updated == incoming.updated, deleted == incoming.deleted, title == incoming.title,
              preview == incoming.preview else { return nil }
        if let tags, let newTags = incoming.tags, tags != newTags { return nil }
        var merged = incoming
        merged.tags = incoming.tags ?? tags
        merged.tagIndexed = (incoming.tagIndexed == true || tagIndexed == true) ? true : nil
        merged.syncDeletion = (incoming.syncDeletion == true || syncDeletion == true) ? true : nil
        guard merged.mergeDateProjection(inspected: creationIndexed, createdAt: createdAt, fallback: dateFallsBackToUpdate),
              merged.mergeNoteSearchProjection(noteSearch) else { return nil }
        return merged
    }
}

/// Inclusive selected civil days, expressed as a half-open date interval.
/// A single omitted endpoint leaves that direction unbounded.
struct CloudFavoriteDateRange: Equatable {
    let start: Date?
    let endExclusive: Date?

    init?(startDay: Date?, endDay: Date?, calendar: Calendar) {
        guard startDay != nil || endDay != nil else { return nil }
        func day(_ date: Date?) -> DateInterval? {
            guard let date, (-86_400...(Double(UInt32.max) + 86_400)).contains(date.timeIntervalSince1970)
            else { return nil }
            return calendar.dateInterval(of: .day, for: date)
        }
        let first = day(startDay)
        let last = day(endDay)
        guard (startDay == nil || first != nil), (endDay == nil || last != nil),
              (first.map { first in last.map { first.start <= $0.start } ?? true } ?? true)
        else { return nil }
        start = first?.start
        endExclusive = last?.end
    }

    func contains(_ timestamp: UInt32?) -> Bool {
        guard let timestamp, timestamp > 0 else { return false }
        let date = Date(timeIntervalSince1970: Double(timestamp))
        return (start.map { date >= $0 } ?? true) && (endExclusive.map { date < $0 } ?? true)
    }
}

/// All selected types are ORed, then intersected with date, keyword and tag.
/// Applies only to already synced records and cannot initiate a network read.
struct CloudFavoriteSearchFilter: Equatable {
    let query: String
    let types: Set<Int32>
    let exactTag: String?
    let dateRange: CloudFavoriteDateRange?

    init(query: String, types: Set<Int32>, exactTag: String?, dateRange: CloudFavoriteDateRange?) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.types = types
        self.exactTag = exactTag
        self.dateRange = dateRange
    }

    var searchesTags: Bool { !query.isEmpty || exactTag != nil }
    var isFiltering: Bool { searchesTags || !types.isEmpty || dateRange != nil }

    func matchesType(_ item: CloudFavorite) -> Bool {
        !item.deleted && (types.isEmpty || types.contains(item.type))
    }

    func matchesScope(_ item: CloudFavorite) -> Bool {
        matchesType(item) && (dateRange.map { $0.contains(item.favoriteDate) } ?? true)
    }

    func matches(_ item: CloudFavorite) -> Bool {
        matchesScope(item) && item.matchesSearch(query, exactTag: exactTag)
    }

    func hasUnknownDate(_ item: CloudFavorite) -> Bool {
        dateRange != nil && matchesType(item) && item.favoriteDate == nil
    }
}

/// One explicitly requested pass over already synced note versions. Only
/// candidate and match identities survive a read, never the body itself.
struct CloudFavoriteNoteBodySearch {
    typealias Target = CloudFavoriteDeleteBatch.Target
    static let maximumInventory = 12_000
    let filter: CloudFavoriteSearchFilter
    let total: Int
    private let targets: [Target]
    private(set) var attempted = 0
    private(set) var matched: Set<Target> = []
    private var resolved = 0

    var unread: Int { total - resolved }
    var next: Target? { targets.indices.contains(attempted) ? targets[attempted] : nil }

    init?(filter: CloudFavoriteSearchFilter, favorites: [CloudFavorite]) {
        guard FavoriteContent.validText(filter.query, max: 256, empty: false),
              favorites.count <= Self.maximumInventory else { return nil }
        var ids = Set<UInt32>()
        var candidates: [Target] = []
        for item in favorites where Self.admits(item, filter: filter) {
            guard ids.insert(item.id).inserted else { return nil }
            if item.sequence > 0 { candidates.append(Target(item)) }
        }
        self.filter = filter
        total = ids.count
        targets = candidates
    }

    /// A transport failure or nonmatching body revision leaves this target
    /// unread, but does not replay it. Out-of-order or duplicate targets
    /// cannot advance or change the result of this pass.
    @discardableResult
    mutating func record(_ target: Target, body: CloudFavoriteNoteBody?) -> Bool {
        guard next == target else { return false }
        attempted += 1
        guard let body, body.matches(id: target.id, sequence: target.sequence) else { return true }
        resolved += 1
        if body.blocks.contains(where: matchesBlock) {
            matched.insert(target)
        }
        return true
    }

    func matches(_ item: CloudFavorite) -> Bool {
        item.sequence > 0 && matched.contains(Target(item)) && Self.admits(item, filter: filter)
    }

    static func admits(_ item: CloudFavorite, filter: CloudFavoriteSearchFilter) -> Bool {
        item.type == 18 && item.valid && filter.matchesScope(item) &&
            (filter.exactTag.map { item.tags?.contains($0) == true } ?? true) && !filter.matches(item)
    }

    private func matchesBlock(_ block: CloudFavoriteNoteBody.Block) -> Bool {
        let searchable: String
        switch block {
        case .text(let text), .todo(let text, _):
            searchable = text
        case .linkedText(let runs):
            searchable = runs.map(\.text).joined()
        case .divider, .image, .video, .attachment, .location:
            return false
        }
        return searchable.localizedStandardContains(filter.query)
    }
}

struct CloudFavoriteRich: Decodable {
    struct Part: Decodable {
        let kind: Int32
        let title: String
        let body: String
        let format: String?
        let original: Bool
        let byteCount: UInt64?

        var valid: Bool {
            kind >= 0 && title.utf8.count <= 256 && body.utf8.count <= 2048 &&
                (byteCount.map { (1...UInt64(UInt32.max)).contains($0) } ?? true) &&
                (format.map { !$0.isEmpty && $0.utf8.count <= 16 && $0.utf8.allSatisfy {
                    (48...57).contains($0) || (97...122).contains($0)
                } } ?? true)
        }
    }

    struct Location: Decodable {
        let latitude: Double
        let longitude: Double
        let name: String
        let address: String

        var valid: Bool {
            (-90...90).contains(latitude) && (-180...180).contains(longitude) &&
                name.utf8.count <= 256 && address.utf8.count <= 512
        }
    }

    let parts: [Part]
    let truncated: Bool
    let link: String?
    let location: Location?
    let publisher: String?
    let caption: String?
    let noteDocument: Bool

    var webAddress: URL? {
        guard let link, !link.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
        else { return nil }
        return FavoriteContent.webAddress(link)
    }

    var hasContent: Bool {
        !parts.isEmpty || webAddress != nil || location != nil || publisher != nil || caption != nil || noteDocument
    }

    var valid: Bool {
        parts.count <= 64 && parts.allSatisfy(\.valid) && (!truncated || parts.count == 64) &&
            (link?.utf8.count ?? 0) <= 8192 && (location?.valid ?? true) &&
            (publisher?.utf8.count ?? 0) <= 256 && (caption?.utf8.count ?? 0) <= 2048
    }
}

struct CloudFavoriteRecord: Decodable, Identifiable {
    let id: UInt32
    let sequence: UInt32
    let deleted: Bool
    let title: String
    let body: String
    let tags: [String]?
    let editableText: Bool
    let editableLink: Bool
    let rich: CloudFavoriteRich
    let locationCopyRevision: String?
    let standaloneOriginal: CloudFavoriteStandaloneOriginal?
    let chatRecordRevision: String?

    func openableStandaloneOriginal(type: Int32) -> CloudFavoriteStandaloneOriginal? {
        guard id > 0, sequence > 0, !deleted, !rich.noteDocument,
              let standaloneOriginal, standaloneOriginal.valid(for: type) else { return nil }
        return standaloneOriginal
    }

    func openableChatRecord(type: Int32) -> String? {
        guard type == 14, id > 0, sequence > 0, !deleted, !rich.noteDocument, standaloneOriginal == nil,
              let chatRecordRevision, CloudFavoriteNoteBody.validRevision(chatRecordRevision)
        else { return nil }
        return chatRecordRevision
    }

    var valid: Bool {
        id > 0 && title.utf8.count <= 256 && body.utf8.count <= 8192 && rich.valid &&
            (!deleted || (title.isEmpty && body.isEmpty && tags == nil && !editableText && !editableLink &&
                          !rich.hasContent && locationCopyRevision == nil && standaloneOriginal == nil &&
                          chatRecordRevision == nil)) &&
            (standaloneOriginal.map { sequence > 0 && !rich.noteDocument && $0.valid } ?? true) &&
            (chatRecordRevision == nil || openableChatRecord(type: 14) != nil) &&
            (tags.map { $0.count <= 12 && $0.allSatisfy { $0.utf8.count <= 80 } } ?? true)
    }
}

/// An ordered projection of an authenticated type-14 favorite. No chat
/// packets, sender IDs, locators, keys, or media retrieval authority.
struct CloudFavoriteChatRecord: Decodable, Equatable {
    static let maximumEntries = 128
    static let maximumBytes = 64 * 1024

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    struct Entry: Decodable, Equatable {
        struct Original: Decodable, Equatable {
            let kind: CloudFavoriteNoteMedia.Kind
            let format: CloudFavoriteNoteMedia.Format
            let byteCount: UInt64
            let name: String?
            let profile: CloudFavoriteStandaloneOriginal.Profile?

            init(from decoder: Decoder) throws {
                let input = try decoder.container(keyedBy: Key.self)
                let kindKey = Key(stringValue: "kind")
                let fields = Set(input.allKeys.map(\.stringValue))
                let required: Set<String> = ["kind", "format", "byteCount"]
                guard required.isSubset(of: fields), fields.isSubset(of: required.union(["name", "profile"])) else {
                    throw DecodingError.dataCorruptedError(forKey: kindKey, in: input,
                                                           debugDescription: "Invalid chat record original fields")
                }
                kind = try input.decode(CloudFavoriteNoteMedia.Kind.self, forKey: kindKey)
                format = try input.decode(CloudFavoriteNoteMedia.Format.self, forKey: Key(stringValue: "format"))
                byteCount = try input.decode(UInt64.self, forKey: Key(stringValue: "byteCount"))
                name = try input.decodeIfPresent(String.self, forKey: Key(stringValue: "name"))
                profile = try input.decodeIfPresent(CloudFavoriteStandaloneOriginal.Profile.self, forKey: Key(stringValue: "profile"))
            }

            fileprivate func valid(for entryKind: Int32) -> Bool {
                guard CloudFavoriteStandaloneOriginal.validMetadata(kind: kind, format: format, byteCount: byteCount,
                                                                    name: name, profile: profile) else { return false }
                return switch (kind, entryKind) {
                case (.image, 2), (.file, 8): true
                case (.video, 4): profile == nil
                case (.video, 15): profile == .sight
                case (.voice, 3), (.voice, 20): byteCount >= 11
                default: false
                }
            }

            var stagingName: String {
                CloudFavoriteStandaloneOriginal.stagingName(kind: kind, format: format, name: name, profile: profile)
            }
        }

        let kind: Int32
        let sender: String
        let time: String
        let title: String
        let text: String
        let address: String?
        let depth: UInt8
        let original: Original?

        var webAddress: URL? { kind == 5 ? address.flatMap(FavoriteNoteWebLink.address) : nil }

        fileprivate var byteCost: Int {
            sender.utf8.count + time.utf8.count + title.utf8.count + text.utf8.count +
                (address?.utf8.count ?? 0) + (original?.name?.utf8.count ?? 0)
        }

        init(from decoder: Decoder) throws {
            let input = try decoder.container(keyedBy: Key.self)
            let kindKey = Key(stringValue: "kind")
            let fields = Set(input.allKeys.map(\.stringValue))
            let required: Set<String> = ["kind", "sender", "time", "title", "text", "depth"]
            guard required.isSubset(of: fields), fields.isSubset(of: required.union(["address", "original"])) else {
                throw DecodingError.dataCorruptedError(forKey: kindKey, in: input,
                                                       debugDescription: "Invalid chat record entry fields")
            }
            kind = try input.decode(Int32.self, forKey: kindKey)
            sender = try input.decode(String.self, forKey: Key(stringValue: "sender"))
            time = try input.decode(String.self, forKey: Key(stringValue: "time"))
            title = try input.decode(String.self, forKey: Key(stringValue: "title"))
            text = try input.decode(String.self, forKey: Key(stringValue: "text"))
            address = try input.decodeIfPresent(String.self, forKey: Key(stringValue: "address"))
            depth = try input.decode(UInt8.self, forKey: Key(stringValue: "depth"))
            original = try input.decodeIfPresent(Original.self, forKey: Key(stringValue: "original"))
            guard kind > 0, depth <= 4, Self.safeDisplay(sender, maximum: 256),
                  Self.safeDisplay(time, maximum: 128), Self.safeDisplay(title, maximum: 256),
                  Self.safeDisplay(text, maximum: 2048),
                  address == nil || webAddress != nil,
                  original.map({ depth == 0 && $0.valid(for: kind) }) ?? true else {
                throw DecodingError.dataCorruptedError(forKey: kindKey, in: input,
                                                       debugDescription: "Invalid chat record entry content")
            }
        }

        fileprivate static func safeDisplay(_ value: String, maximum: Int) -> Bool {
            FavoriteContent.validText(value, max: maximum, empty: true) &&
                !value.unicodeScalars.contains { scalar in
                    [0x061c, 0x200e, 0x200f, 0xfffe, 0xffff].contains(scalar.value) ||
                        (0x202a...0x202e).contains(scalar.value) || (0x2066...0x206f).contains(scalar.value)
                }
        }
    }

    let id: UInt32
    let sequence: UInt32
    let revision: String
    let title: String
    let entries: [Entry]
    let truncated: Bool

    init(from decoder: Decoder) throws {
        let input = try decoder.container(keyedBy: Key.self)
        let idKey = Key(stringValue: "id")
        let entriesKey = Key(stringValue: "entries")
        guard Set(input.allKeys.map(\.stringValue)) == ["id", "sequence", "revision", "title", "entries", "truncated"] else {
            throw DecodingError.dataCorruptedError(forKey: idKey, in: input,
                                                   debugDescription: "Invalid chat record fields")
        }
        id = try input.decode(UInt32.self, forKey: idKey)
        sequence = try input.decode(UInt32.self, forKey: Key(stringValue: "sequence"))
        revision = try input.decode(String.self, forKey: Key(stringValue: "revision"))
        title = try input.decode(String.self, forKey: Key(stringValue: "title"))
        truncated = try input.decode(Bool.self, forKey: Key(stringValue: "truncated"))
        guard id > 0, sequence > 0, CloudFavoriteNoteBody.validRevision(revision),
              Entry.safeDisplay(title, maximum: 256) else {
            throw DecodingError.dataCorruptedError(forKey: idKey, in: input,
                                                   debugDescription: "Invalid chat record identity")
        }
        var collection = try input.nestedUnkeyedContainer(forKey: entriesKey)
        var remaining = Self.maximumBytes - title.utf8.count
        var parts: [Entry] = []
        while !collection.isAtEnd {
            guard parts.count < Self.maximumEntries else {
                throw DecodingError.dataCorruptedError(forKey: entriesKey, in: input,
                                                       debugDescription: "Too many chat record entries")
            }
            let entry = try collection.decode(Entry.self)
            guard entry.byteCost <= remaining else {
                throw DecodingError.dataCorruptedError(forKey: entriesKey, in: input,
                                                       debugDescription: "Chat record exceeds its byte limit")
            }
            remaining -= entry.byteCost
            parts.append(entry)
        }
        entries = parts
    }

    func matches(id: UInt32, sequence: UInt32, revision: String) -> Bool {
        self.id == id && self.sequence == sequence && self.revision == revision
    }

    func openableOriginal(at index: UInt8) -> Entry.Original? {
        guard Int(index) < Self.maximumEntries, entries.indices.contains(Int(index)) else { return nil }
        return entries[Int(index)].original
    }
}

enum FavoriteNoteWebLink {
    static let maxAddressBytes = 2048
    static let maxTotalAddressBytes = 16 * 1024
    static let maxLinks = 64
    static let maxRuns = 2 * maxLinks + 1
    static let maxLabelBytes = 256

    static func validLabel(_ text: String) -> Bool {
        guard (1...maxLabelBytes).contains(text.utf8.count),
              text.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) else { return false }
        return !text.unicodeScalars.contains { scalar in
            let raw = scalar.value
            return scalar.properties.generalCategory == .control ||
                [0x061c, 0x200b, 0x200e, 0x200f, 0xfeff, 0xfffe, 0xffff].contains(raw) ||
                (0x2028...0x202e).contains(raw) || (0x2066...0x206f).contains(raw)
        }
    }

    /// Same address boundary as chat link review: no credential-bearing or
    /// opaque URL and no authority escapes. The returned URL is what is shown
    /// in confirmation, and is never used for a preview request.
    static func address(_ raw: String) -> URL? {
        guard (1...maxAddressBytes).contains(raw.utf8.count), !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: {
                  [0x5c, 0xfffe, 0xffff].contains($0.value) || $0.properties.generalCategory == .format ||
                      CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              let delimiter = raw.range(of: "://"),
              let authority = raw[delimiter.upperBound...].split(maxSplits: 1,
                  omittingEmptySubsequences: false, whereSeparator: { "/?#".contains($0) }).first,
              !authority.isEmpty, !authority.unicodeScalars.contains(where: { $0.value == 0x40 || $0.value == 0x25 }),
              authority.last != ":",
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        guard let url = parts.url, url.absoluteString.utf8.count <= maxAddressBytes else { return nil }
        return url
    }
}

enum FavoriteNoteStructure {
    static let maxTaskBytes = 8 * 1024

    /// Authoring is single-line. Published older notes may contain line
    /// breaks and use the less restrictive normal body decoder for display.
    static func validTodo(_ text: String, maximum: Int = maxTaskBytes) -> Bool {
        FavoriteContent.validText(text, max: maximum, empty: false) &&
            !text.unicodeScalars.contains { [10, 13, 0x85, 0x2028, 0x2029, 0xfffe, 0xffff].contains($0.value) }
    }
}

/// Ordered, native-validated cloud note body. Media blocks never contain
/// URLs, attachment bytes, or portable permissions to fetch those files.
struct CloudFavoriteNoteBody: Decodable, Equatable {
    struct Attachment: Equatable {
        enum Kind: String, Decodable {
            case voice
            case chatVoice = "chat_voice"
            case file
        }

        let kind: Kind
        let title: String
        let format: String?
        let byteCount: UInt64?
        var openable: Bool? = nil

        var openKind: CloudFavoriteNoteMedia.Kind? {
            guard openable == true, let byteCount else { return nil }
            let admitted: CloudFavoriteNoteMedia.Kind
            switch kind {
            case .file: admitted = .file
            case .voice:
                guard format == "silk" else { return nil }
                admitted = .voice
            case .chatVoice:
                guard format == "silk", byteCount >= 11 else { return nil }
                admitted = .voice
            }
            return (1...admitted.maxBytes).contains(byteCount) ? admitted : nil
        }

        var isLayoutPDF: Bool {
            guard openable == true, kind == .file, format == "pdf", FavoriteNotePDF.validName(title),
                  let byteCount, (UInt64(FavoriteNotePDF.minBytes)...UInt64(FavoriteNotePDF.maxBytes)).contains(byteCount)
            else { return false }
            return true
        }

        var valid: Bool {
            (isLayoutPDF || FavoriteContent.validText(title, max: 256, empty: true)) &&
                (format.map { value in
                    (1...16).contains(value.utf8.count) && value.utf8.allSatisfy {
                        (48...57).contains($0) || (97...122).contains($0)
                    }
                } ?? true) &&
                (byteCount.map { (1...UInt64(UInt32.max)).contains($0) } ?? true)
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// Only reported metadata. Without a coordinate-system proof it is not
    /// a map target, a location permission, a resource, or a navigable URL.
    struct Location: Decodable, Equatable, Sendable {
        let latitude: Double
        let longitude: Double
        let name: String
        let address: String

        var valid: Bool {
            latitude.isFinite && longitude.isFinite &&
                (-90...90).contains(latitude) && (-180...180).contains(longitude) &&
                Self.validLabel(name, limit: 256) && Self.validLabel(address, limit: 512)
        }

        private static func validLabel(_ value: String, limit: Int) -> Bool {
            value.utf8.count <= limit && !value.unicodeScalars.contains { scalar in
                let raw = scalar.value
                return scalar.properties.generalCategory == .control ||
                    [0x061c, 0x200e, 0x200f, 0x2028, 0x2029, 0xfffe, 0xffff].contains(raw) ||
                    (0x202a...0x202e).contains(raw) || (0x2066...0x206f).contains(raw)
            }
        }

        init?(reported: CloudFavoriteRich.Location) {
            latitude = reported.latitude
            longitude = reported.longitude
            name = reported.name
            address = reported.address
            guard valid else { return nil }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            let latitudeKey = Key(stringValue: "latitude")
            guard Set(container.allKeys.map(\.stringValue)) == ["latitude", "longitude", "name", "address"]
            else {
                throw DecodingError.dataCorruptedError(forKey: latitudeKey, in: container,
                                                       debugDescription: "Invalid note location metadata")
            }
            latitude = try container.decode(Double.self, forKey: latitudeKey)
            longitude = try container.decode(Double.self, forKey: Key(stringValue: "longitude"))
            name = try container.decode(String.self, forKey: Key(stringValue: "name"))
            address = try container.decode(String.self, forKey: Key(stringValue: "address"))
            guard valid else {
                throw DecodingError.dataCorruptedError(forKey: latitudeKey, in: container,
                                                       debugDescription: "Invalid note location metadata")
            }
        }
    }

    struct LinkRun: Decodable, Equatable {
        let text: String
        let address: String?

        var url: URL? { address.flatMap(FavoriteNoteWebLink.address) }
        var valid: Bool {
            FavoriteContent.validText(text, max: 64 * 1024, empty: true) &&
                (address?.utf8.count ?? 0) <= FavoriteNoteWebLink.maxAddressBytes
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            let textKey = Key(stringValue: "text")
            guard Set(values.allKeys.map(\.stringValue)) == ["text", "address"] else {
                throw DecodingError.dataCorruptedError(forKey: textKey, in: values, debugDescription: "Invalid note link run")
            }
            text = try values.decode(String.self, forKey: textKey)
            address = try values.decodeIfPresent(String.self, forKey: Key(stringValue: "address"))
            guard valid else {
                throw DecodingError.dataCorruptedError(forKey: textKey, in: values, debugDescription: "Invalid note link run")
            }
        }
    }

    struct LinkSlot: Decodable, Hashable, Comparable {
        let block: Int
        let run: Int

        init(block: Int, run: Int) { self.block = block; self.run = run }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            let blockKey = Key(stringValue: "block")
            guard Set(values.allKeys.map(\.stringValue)) == ["block", "run"] else {
                throw DecodingError.dataCorruptedError(forKey: blockKey, in: values, debugDescription: "Invalid note link slot")
            }
            block = try values.decode(Int.self, forKey: blockKey)
            run = try values.decode(Int.self, forKey: Key(stringValue: "run"))
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.block == rhs.block ? lhs.run < rhs.run : lhs.block < rhs.block
        }
    }

    enum Block: Decodable, Equatable {
        case text(String)
        case linkedText([LinkRun])
        case todo(text: String, checked: Bool)
        case divider
        case image(position: UInt8)
        case video(position: UInt8)
        case attachment(Attachment)
        case location(Location)

        var retainedText: String? {
            switch self {
            case .text(let text): text
            case .linkedText(let runs): runs.map(\.text).joined()
            default: nil
            }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            let kind = Key(stringValue: "kind")
            let fields = Set(values.allKeys.map(\.stringValue))
            switch try values.decode(String.self, forKey: kind) {
            case "text" where fields == ["kind", "text"]:
                self = .text(try values.decode(String.self, forKey: Key(stringValue: "text")))
            case "linked_text" where fields == ["kind", "runs"]:
                let runs = try values.decode([LinkRun].self, forKey: Key(stringValue: "runs"))
                guard (1...FavoriteNoteWebLink.maxRuns).contains(runs.count) else {
                    throw DecodingError.dataCorruptedError(forKey: kind, in: values, debugDescription: "Invalid note link runs")
                }
                self = .linkedText(runs)
            case "todo" where fields == ["kind", "text", "checked"]:
                self = .todo(text: try values.decode(String.self, forKey: Key(stringValue: "text")),
                             checked: try values.decode(Bool.self, forKey: Key(stringValue: "checked")))
            case "divider" where fields == ["kind"]:
                self = .divider
            case "location" where fields == ["kind", "location"]:
                self = .location(try values.decode(Location.self, forKey: Key(stringValue: "location")))
            case "image" where fields == ["kind", "position"]:
                self = .image(position: try values.decode(UInt8.self, forKey: Key(stringValue: "position")))
            case "video" where fields == ["kind", "position"]:
                self = .video(position: try values.decode(UInt8.self, forKey: Key(stringValue: "position")))
            case "attachment" where fields.isSubset(of: ["kind", "attachmentType", "title", "format", "byteCount", "openable"]):
                let attachment = Attachment(
                    kind: try values.decode(Attachment.Kind.self, forKey: Key(stringValue: "attachmentType")),
                    title: try values.decode(String.self, forKey: Key(stringValue: "title")),
                    format: try values.decodeIfPresent(String.self, forKey: Key(stringValue: "format")),
                    byteCount: try values.decodeIfPresent(UInt64.self, forKey: Key(stringValue: "byteCount")),
                    openable: try values.decodeIfPresent(Bool.self, forKey: Key(stringValue: "openable")))
                guard attachment.valid else {
                    throw DecodingError.dataCorruptedError(forKey: kind, in: values,
                                                           debugDescription: "Invalid cloud note attachment metadata")
                }
                self = .attachment(attachment)
            default:
                throw DecodingError.dataCorruptedError(forKey: kind, in: values,
                                                       debugDescription: "Invalid cloud note body block")
            }
        }
    }

    let id: UInt32
    let sequence: UInt32
    let blocks: [Block]
    let editRevision: String?
    let editableTextBlocks: [UInt8]?
    let editableTodoBlocks: [UInt8]?
    let editableLinkSlots: [LinkSlot]?
    let canAppendLinks: Bool?
    let canRemoveLinks: Bool?
    let canInsertParagraphs: Bool?
    let removableParagraphs: [UInt8]?
    let insertableBlockKinds: [String]?
    let removableNoteBlocks: [UInt8]?
    let editableMediaLayout: Bool?
    let resourceRevision: String?
    let editableTodoTextBlocks: [UInt8]?

    static func validRevision(_ revision: String) -> Bool {
        revision.utf8.count == 64 &&
            revision.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func openableAttachment(at index: UInt8)
        -> (metadata: Attachment, kind: CloudFavoriteNoteMedia.Kind, revision: String)? {
        guard id > 0, sequence > 0, let resourceRevision, Self.validRevision(resourceRevision),
              index < 64, blocks.indices.contains(Int(index)),
              case .attachment(let metadata) = blocks[Int(index)], let kind = metadata.openKind
        else { return nil }
        return (metadata, kind, resourceRevision)
    }

    func linkRun(at slot: LinkSlot) -> LinkRun? {
        guard blocks.indices.contains(slot.block), case .linkedText(let runs) = blocks[slot.block],
              runs.indices.contains(slot.run) else { return nil }
        return runs[slot.run]
    }

    var hasReadOnlyAttachments: Bool {
        blocks.contains { block in
            if case .attachment(let attachment) = block { return !attachment.isLayoutPDF }
            return false
        }
    }

    var hasStructuralBlocks: Bool {
        blocks.contains { block in
            switch block {
            case .todo, .divider: true
            default: false
            }
        }
    }

    var requiresNonblankTextReplacements: Bool {
        hasStructuralBlocks || blocks.contains { block in
            if case .attachment(let item) = block { return item.kind == .voice }
            return false
        }
    }

    var hasLocationBlocks: Bool {
        blocks.contains { if case .location = $0 { true } else { false } }
    }

    private var authenticatedEditRevision: String? {
        guard !hasReadOnlyAttachments, let editRevision, Self.validRevision(editRevision) else { return nil }
        return editRevision
    }

    private var authenticatedTextEditRevision: String? {
        if let revision = authenticatedEditRevision { return revision }
        // The narrow text rule leaves any classic voice row untouched and
        // never changes its ordinal. Other read-only types stay uneditable.
        guard let editRevision, Self.validRevision(editRevision), resourceRevision == editRevision,
              (1...64).contains(blocks.count), blocks.enumerated().allSatisfy({ index, block in
                  guard case .attachment(let item) = block, !item.isLayoutPDF else { return true }
                  return item.kind == .voice && openableAttachment(at: UInt8(index))?.kind == .voice
              }) else { return nil }
        return editRevision
    }

    private var admittedRevision: String? { hasStructuralBlocks ? nil : authenticatedEditRevision }

    // Unlike text/link edits, a native-approved layout keeps structural
    // blocks byte-for-byte and only changes independently represented assets.
    var admittedMediaLayoutRevision: String? { editableMediaLayout == true ? authenticatedEditRevision : nil }

    var admittedTodoRevision: String? { admittedTodoIndices != nil ? authenticatedEditRevision : nil }

    var admittedTodoIndices: [UInt8]? {
        guard authenticatedEditRevision != nil, let editableTodoBlocks, (1...64).contains(editableTodoBlocks.count),
              zip(editableTodoBlocks, editableTodoBlocks.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              editableTodoBlocks.allSatisfy({ index in
                  guard blocks.indices.contains(Int(index)), case .todo = blocks[Int(index)] else { return false }
                  return true
              }) else { return nil }
        return editableTodoBlocks
    }

    var admittedTodoTextIndices: [UInt8]? {
        guard let admittedTodoIndices, let editableTodoTextBlocks,
              (1...64).contains(editableTodoTextBlocks.count),
              zip(editableTodoTextBlocks, editableTodoTextBlocks.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              Set(editableTodoTextBlocks).isSubset(of: Set(admittedTodoIndices)) else { return nil }
        return editableTodoTextBlocks
    }

    var admittedLinkRevision: String? { admittedLinkSlots != nil ? authenticatedEditRevision : nil }

    // Native may approve replacing exact existing runs in a structured
    // note without granting any link insertion/removal capability.
    var admittedLinkSlots: [LinkSlot]? {
        guard id > 0, sequence > 0, sequence < UInt32.max,
              authenticatedEditRevision != nil, let editableLinkSlots,
              (1...FavoriteNoteWebLink.maxLinks).contains(editableLinkSlots.count),
              zip(editableLinkSlots, editableLinkSlots.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              editableLinkSlots.allSatisfy({ slot in
                  guard let run = linkRun(at: slot), run.url != nil else { return false }
                  return FavoriteNoteWebLink.validLabel(run.text)
              }) else { return nil }
        return editableLinkSlots
    }

    var admitsLinkAppend: Bool {
        canAppendLinks == true && linkStructureRevision != nil
    }

    var admittedLinkRemovalSlots: [LinkSlot]? {
        canRemoveLinks == true && linkStructureRevision != nil ? admittedLinkSlots : nil
    }

    private var linkStructureRevision: String? {
        guard id > 0, sequence > 0, sequence < UInt32.max else { return nil }
        return authenticatedEditRevision
    }

    var admittedLinkStructureRevision: String? {
        admitsLinkAppend || admittedLinkRemovalSlots != nil ? linkStructureRevision : nil
    }

    private var paragraphRevision: String? {
        guard id > 0, sequence > 0, sequence < UInt32.max, (1...64).contains(blocks.count) else { return nil }
        return admittedRevision
    }

    var admitsParagraphInsertion: Bool { canInsertParagraphs == true && paragraphRevision != nil }

    var admittedParagraphRemovals: [UInt8]? {
        guard paragraphRevision != nil, let removableParagraphs, (1...64).contains(removableParagraphs.count),
              zip(removableParagraphs, removableParagraphs.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              removableParagraphs.allSatisfy({ index in
                  guard blocks.indices.contains(Int(index)), case .text = blocks[Int(index)] else { return false }
                  return true
              })
        else { return nil }
        return removableParagraphs
    }

    var admittedParagraphRevision: String? {
        admitsParagraphInsertion || admittedParagraphRemovals != nil ? paragraphRevision : nil
    }

    private var blockStructureRevision: String? {
        guard id > 0, sequence > 0, sequence < UInt32.max, (1...64).contains(blocks.count) else { return nil }
        return authenticatedEditRevision
    }

    var admittedBlockInsertionKinds: [CloudFavoriteNoteBlockEdit.Kind] {
        guard blockStructureRevision != nil, let insertableBlockKinds, (1...3).contains(insertableBlockKinds.count),
              Set(insertableBlockKinds).count == insertableBlockKinds.count else { return [] }
        let kinds = insertableBlockKinds.compactMap(CloudFavoriteNoteBlockEdit.Kind.init(rawValue:))
        return kinds.count == insertableBlockKinds.count ? kinds : []
    }

    var admittedBlockRemovals: [UInt8]? {
        guard blockStructureRevision != nil, let removableNoteBlocks, (1...64).contains(removableNoteBlocks.count),
              zip(removableNoteBlocks, removableNoteBlocks.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              removableNoteBlocks.allSatisfy({ index in
                  guard blocks.indices.contains(Int(index)) else { return false }
                  switch blocks[Int(index)] {
                  case .text, .todo, .divider: return true
                  default: return false
                  }
              })
        else { return nil }
        return removableNoteBlocks
    }

    var admittedBlockRevision: String? {
        !admittedBlockInsertionKinds.isEmpty || admittedBlockRemovals != nil ? blockStructureRevision : nil
    }

    /// Invalid or absent edit admission does not prevent reading the note.
    var admittedEditableIndices: [UInt8]? {
        guard authenticatedTextEditRevision != nil, let editableTextBlocks, (1...64).contains(editableTextBlocks.count),
              Set(editableTextBlocks).count == editableTextBlocks.count,
              editableTextBlocks.allSatisfy({ index in
                  guard blocks.indices.contains(Int(index)), case .text = blocks[Int(index)] else { return false }
                  return true
              })
        else { return nil }
        return editableTextBlocks.sorted()
    }

    func matches(id expectedID: UInt32, sequence expectedSequence: UInt32) -> Bool {
        guard id > 0, sequence > 0, id == expectedID, sequence == expectedSequence,
              (1...64).contains(blocks.count) else { return false }
        var remaining = 64 * 1024
        var links = 0
        var addressBytes = 0
        for block in blocks {
            switch block {
            case .text(let text), .todo(let text, _):
                guard FavoriteContent.validText(text, max: remaining, empty: true) else { return false }
                remaining -= text.utf8.count
            case .linkedText(let runs):
                guard (1...FavoriteNoteWebLink.maxRuns).contains(runs.count) else { return false }
                for run in runs {
                    let count = run.text.utf8.count
                    guard run.valid, count <= remaining else { return false }
                    remaining -= count
                    if let address = run.address {
                        links += 1
                        addressBytes += address.utf8.count
                        guard links <= FavoriteNoteWebLink.maxLinks, addressBytes <= FavoriteNoteWebLink.maxTotalAddressBytes
                        else { return false }
                    }
                }
            case .divider: break
            case .image(let position), .video(let position):
                guard (1...64).contains(position) else { return false }
            case .attachment(let attachment):
                guard attachment.valid else { return false }
            case .location(let location):
                guard location.valid else { return false }
            }
        }
        return true
    }
}

/// Validated metadata for one standalone original, without a URL or CDN key.
struct CloudFavoriteStandaloneOriginal: Decodable, Equatable, Sendable {
    enum Profile: String, Decodable, Sendable { case sight }

    let kind: CloudFavoriteNoteMedia.Kind
    let format: CloudFavoriteNoteMedia.Format
    let byteCount: UInt64
    let revision: String
    let name: String?
    let profile: Profile?

    var valid: Bool {
        CloudFavoriteNoteBody.validRevision(revision) &&
            Self.validMetadata(kind: kind, format: format, byteCount: byteCount, name: name, profile: profile)
    }

    fileprivate static func validMetadata(kind: CloudFavoriteNoteMedia.Kind, format: CloudFavoriteNoteMedia.Format,
                                         byteCount: UInt64, name: String?, profile: Profile?) -> Bool {
        guard (1...kind.maxBytes).contains(byteCount) else { return false }
        return switch (kind, format) {
        case (.image, .jpg), (.image, .jpeg), (.image, .png), (.voice, .silk): name == nil && profile == nil
        case (.video, .mp4): name == nil
        case (.file, .file): profile == nil && (name?.utf8.count ?? 0) <= 256
        default: false
        }
    }

    func valid(for favoriteType: Int32) -> Bool {
        guard valid else { return false }
        return switch (kind, favoriteType) {
        case (.image, 2), (.voice, 3), (.file, 8): true
        case (.video, 4): profile == nil
        case (.video, 16): profile == .sight
        default: false
        }
    }

    var stagingName: String {
        Self.stagingName(kind: kind, format: format, name: name, profile: profile)
    }

    fileprivate static func stagingName(kind: CloudFavoriteNoteMedia.Kind, format: CloudFavoriteNoteMedia.Format,
                                       name: String?, profile: Profile?) -> String {
        switch kind {
        case .image: "wechat-favorite-image." + format.rawValue
        case .video: profile == .sight ? "wechat-favorite-short-video.mp4" : "wechat-favorite-video.mp4"
        case .voice: "wechat-favorite-voice.silk"
        case .file: Self.safeExportName(name)
        }
    }

    private static func safeExportName(_ advertised: String?) -> String {
        let fallback = "wechat-favorite-file.bin"
        // Only a conservative, ordinary basename can reach a filesystem
        // path. An unrecognized extension remains exportable as opaque bytes.
        let ordinary: Set<String> = ["pdf", "txt", "rtf", "csv", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                                     "jpg", "jpeg", "png", "gif", "heic", "mp4", "mp3", "wav", "zip", "7z", "rar"]
        guard let name = advertised, (1...120).contains(name.utf8.count), !name.hasPrefix("."),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { scalar in
                  let cat = scalar.properties.generalCategory
                  return cat == .control || cat == .format || cat == .lineSeparator || cat == .paragraphSeparator ||
                      [0x22, 0x2a, 0x2f, 0x3a, 0x3c, 0x3e, 0x3f, 0x5c, 0x7c, 0xfffe, 0xffff].contains(scalar.value)
              }),
              let dot = name.lastIndex(of: "."), ordinary.contains(name[name.index(after: dot)...].lowercased())
        else { return fallback }
        return name
    }
}

/// Receipt for bytes written to the caller's protected file, not a locator.
struct CloudFavoriteNoteMedia: Decodable, Equatable, Sendable {
    static let maxBytes: UInt64 = 24 * 1024 * 1024

    enum VoiceSource: Sendable {
        case note, noteChatVoice, standalone, chatRecord

        /// The native reader validates the complete framed payload before it
        /// reaches Swift. This only keeps the two projected domains distinct.
        func acceptsPrefix(_ source: Data) -> Bool {
            let marker = "#!SILK_V3".utf8
            if source.starts(with: marker) { return true }
            guard let prefix = source.first, source.dropFirst().starts(with: marker) else { return false }
            if prefix == 2 { return true }
            switch self {
            case .note: return false
            case .noteChatVoice, .standalone, .chatRecord: return prefix == 0 || prefix == 3
            }
        }
    }

    enum Kind: String, Decodable, Sendable {
        case image, video, file, voice

        var maxBytes: UInt64 {
            switch self {
            case .image: 16 * 1024 * 1024
            case .voice: 2 * 1024 * 1024
            case .file, .video: CloudFavoriteNoteMedia.maxBytes
            }
        }
        var stagingName: String {
            switch self {
            case .image: "note-image"
            case .video: "note-video.mp4"
            case .file: "note-file.bin"
            case .voice: "note-voice.silk"
            }
        }
        func block(position: UInt8) -> CloudFavoriteNoteBody.Block? {
            switch self {
            case .image: .image(position: position)
            case .video: .video(position: position)
            case .file, .voice: nil
            }
        }
    }

    enum Format: String, Decodable, Sendable { case jpg, jpeg, png, mp4, file, silk }

    let id: UInt32
    let sequence: UInt32
    let position: UInt8?
    let attachmentBlock: UInt8?
    let standaloneRevision: String?
    let chatRecordEntry: UInt8?
    let chatRecordRevision: String?
    let profile: CloudFavoriteStandaloneOriginal.Profile?
    let kind: Kind
    let byteCount: UInt64
    let format: Format

    private func matches(id expectedID: UInt32, sequence expectedSequence: UInt32, kind expectedKind: Kind) -> Bool {
        guard id > 0, id == expectedID, sequence > 0, sequence == expectedSequence, kind == expectedKind,
              (1...kind.maxBytes).contains(byteCount) else { return false }
        return switch (kind, format) {
        case (.image, .jpg), (.image, .jpeg), (.image, .png), (.video, .mp4), (.file, .file), (.voice, .silk): true
        default: false
        }
    }

    func matches(id expectedID: UInt32, sequence expectedSequence: UInt32,
                 position expectedPosition: UInt8, kind expectedKind: Kind) -> Bool {
        guard (kind == .image || kind == .video), attachmentBlock == nil, standaloneRevision == nil, profile == nil,
              chatRecordEntry == nil, chatRecordRevision == nil,
              let position, (1...64).contains(position), position == expectedPosition else { return false }
        return matches(id: expectedID, sequence: expectedSequence, kind: expectedKind)
    }

    func matches(id expectedID: UInt32, sequence expectedSequence: UInt32, attachmentBlock expectedBlock: UInt8,
                 kind expectedKind: Kind, advertisedBytes: UInt64) -> Bool {
        guard (kind == .file || kind == .voice), position == nil, standaloneRevision == nil, profile == nil,
              chatRecordEntry == nil, chatRecordRevision == nil, let attachmentBlock,
              attachmentBlock < 64, attachmentBlock == expectedBlock, byteCount == advertisedBytes else { return false }
        return matches(id: expectedID, sequence: expectedSequence, kind: expectedKind)
    }

    func matches(id expectedID: UInt32, sequence expectedSequence: UInt32,
                 standalone original: CloudFavoriteStandaloneOriginal) -> Bool {
        guard original.valid, position == nil, attachmentBlock == nil, chatRecordEntry == nil, chatRecordRevision == nil,
              standaloneRevision == original.revision, profile == original.profile, format == original.format,
              byteCount == original.byteCount else { return false }
        return matches(id: expectedID, sequence: expectedSequence, kind: original.kind)
    }

    func matches(chatRecord transcript: CloudFavoriteChatRecord, entry: UInt8) -> Bool {
        guard position == nil, attachmentBlock == nil, standaloneRevision == nil,
              chatRecordEntry == entry, chatRecordRevision == transcript.revision,
              let original = transcript.openableOriginal(at: entry),
              profile == original.profile, format == original.format, byteCount == original.byteCount else { return false }
        return matches(id: transcript.id, sequence: transcript.sequence, kind: original.kind)
    }

    static func validMP4Header(_ header: ArraySlice<UInt8>) -> Bool {
        guard (16...512).contains(header.count) else { return false }
        let bytes = Array(header)
        guard bytes[4..<8].elementsEqual("ftyp".utf8) else { return false }
        let size = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (16...bytes.count).contains(size), (size - 16).isMultiple(of: 4),
              let major = String(bytes: bytes[8..<12], encoding: .ascii), major != "qt  " else { return false }
        let supported = ["isom", "iso2", "iso3", "iso4", "iso5", "iso6", "iso7", "iso8", "iso9",
                         "mp41", "mp42", "avc1", "hvc1", "M4V ", "MSNV"]
        return supported.contains(major) || stride(from: 16, to: size, by: 4).contains { offset in
            String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii).map(supported.contains) == true
        }
    }
}

enum CloudFavoriteOutcome: String, Codable {
    case accepted, rejected
    case notSubmitted = "not_submitted"
    case needsReview = "needs_review"
}

enum CloudFavoriteNoteSaveIssue: String, Decodable {
    case invalidNote = "invalid_note"
    case locationNotVerified = "location_not_verified"
    case uploadRouteUnavailable = "upload_route_unavailable"
    case videoRouteUnavailable = "video_route_unavailable"
    case mediaUploadFailed = "media_upload_failed"
    case bodyUploadFailed = "body_upload_failed"
    case registrationNotSent = "registration_not_sent"
    case registrationRefused = "registration_refused"
    case registrationResourcesRefused = "registration_resources_refused"
    case registrationUnconfirmed = "registration_unconfirmed"
    case readbackUnconfirmed = "readback_unconfirmed"

    fileprivate func permits(outcome: CloudFavoriteOutcome, id: UInt32?, mixed: Bool) -> Bool {
        if self == .readbackUnconfirmed { return outcome == .needsReview && (id ?? 0) > 0 }
        guard id == nil else { return false }
        switch self {
        case .invalidNote, .uploadRouteUnavailable:
            return outcome == .notSubmitted
        case .videoRouteUnavailable:
            return mixed && outcome == .notSubmitted
        case .locationNotVerified, .mediaUploadFailed:
            return mixed && (outcome == .notSubmitted || outcome == .needsReview)
        case .bodyUploadFailed:
            return outcome == .notSubmitted || outcome == .needsReview
        case .registrationNotSent, .registrationRefused, .registrationResourcesRefused, .registrationUnconfirmed:
            return outcome == .needsReview
        case .readbackUnconfirmed: return false
        }
    }
}

enum CloudFavoriteInlineSaveIssue: String, Decodable {
    case registrationRefused = "registration_refused"
    case registrationResourcesRefused = "registration_resources_refused"
    case registrationUnconfirmed = "registration_unconfirmed"
    case readbackUnconfirmed = "readback_unconfirmed"

    fileprivate func permits(outcome: CloudFavoriteOutcome, id: UInt32?) -> Bool {
        switch self {
        case .registrationRefused, .registrationResourcesRefused:
            outcome == .rejected && id == nil
        case .registrationUnconfirmed:
            outcome == .needsReview && id == nil
        case .readbackUnconfirmed:
            outcome == .needsReview && (id ?? 0) > 0
        }
    }
}

struct CloudFavoriteReceipt: Decodable {
    let outcome: CloudFavoriteOutcome
    let id: UInt32?
    let deleteResults: [CloudFavoriteDeleteBatch.DeletionResult]?
    let tagResults: [CloudFavoriteTagBatch.TagResult]?
    let noteSaveIssue: CloudFavoriteNoteSaveIssue?
    let inlineSaveIssue: CloudFavoriteInlineSaveIssue?
    private let noteSaveIssuePresent: Bool
    private let inlineSaveIssuePresent: Bool
    private let singleDeleteResultHasExtras: Bool
    private let batchDeleteResultHasExtras: Bool

    private enum CodingKeys: String, CodingKey {
        case outcome, id, deleteResults, tagResults, noteSaveIssue, inlineSaveIssue
    }
    private struct WireKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(outcome: CloudFavoriteOutcome, id: UInt32?, deleteResults: [CloudFavoriteDeleteBatch.DeletionResult]? = nil,
         tagResults: [CloudFavoriteTagBatch.TagResult]? = nil, noteSaveIssue: CloudFavoriteNoteSaveIssue? = nil,
         inlineSaveIssue: CloudFavoriteInlineSaveIssue? = nil) {
        self.outcome = outcome
        self.id = id
        self.deleteResults = deleteResults
        self.tagResults = tagResults
        self.noteSaveIssue = noteSaveIssue
        self.inlineSaveIssue = inlineSaveIssue
        noteSaveIssuePresent = noteSaveIssue != nil
        inlineSaveIssuePresent = inlineSaveIssue != nil
        singleDeleteResultHasExtras = deleteResults != nil || tagResults != nil || noteSaveIssue != nil || inlineSaveIssue != nil
        batchDeleteResultHasExtras = tagResults != nil || noteSaveIssue != nil || inlineSaveIssue != nil
    }

    init(from decoder: Decoder) throws {
        let input = try decoder.container(keyedBy: CodingKeys.self)
        outcome = try input.decode(CloudFavoriteOutcome.self, forKey: .outcome)
        id = try input.decodeIfPresent(UInt32.self, forKey: .id)
        deleteResults = try input.decodeIfPresent([CloudFavoriteDeleteBatch.DeletionResult].self, forKey: .deleteResults)
        tagResults = try input.decodeIfPresent([CloudFavoriteTagBatch.TagResult].self, forKey: .tagResults)
        // Diagnostics are optional evidence, never a reason to promote a
        // receipt or to expose raw, unknown native error text.
        noteSaveIssuePresent = input.contains(.noteSaveIssue) && (try? input.decodeNil(forKey: .noteSaveIssue)) != true
        noteSaveIssue = try? input.decode(CloudFavoriteNoteSaveIssue.self, forKey: .noteSaveIssue)
        inlineSaveIssuePresent = input.contains(.inlineSaveIssue)
        inlineSaveIssue = try? input.decode(CloudFavoriteInlineSaveIssue.self, forKey: .inlineSaveIssue)
        let raw = try decoder.container(keyedBy: WireKey.self)
        singleDeleteResultHasExtras = raw.allKeys.contains { $0.stringValue != "outcome" && $0.stringValue != "id" }
        batchDeleteResultHasExtras = raw.allKeys.contains {
            $0.stringValue != "outcome" && $0.stringValue != "id" && $0.stringValue != "deleteResults"
        }
    }

    fileprivate func acknowledgesSingleDeletion(of target: UInt32) -> Bool {
        target > 0 && outcome == .accepted && id == target && !singleDeleteResultHasExtras
    }

    fileprivate func orderedBatchDeletionResults(for targets: [CloudFavoriteDeleteBatch.Target])
        -> [CloudFavoriteDeleteBatch.DeletionResult]? {
        guard outcome == .accepted, id == nil, !batchDeleteResultHasExtras, let deleteResults,
              CloudFavoriteDeleteBatch.valid(targets), deleteResults.map(\.id) == targets.map(\.id) else { return nil }
        return deleteResults
    }

    func admittedNoteSaveIssue(for kind: String) -> CloudFavoriteNoteSaveIssue? {
        guard kind == "save_note" || kind == "save_mixed_note", deleteResults == nil, tagResults == nil,
              let noteSaveIssue, noteSaveIssue.permits(outcome: outcome, id: id, mixed: kind == "save_mixed_note")
        else { return nil }
        return noteSaveIssue
    }

    func retainableNoteSaveAcknowledgement(for kind: String) -> UInt32? {
        guard kind == "save_note" || kind == "save_mixed_note", outcome == .needsReview,
              deleteResults == nil, tagResults == nil, let id, id > 0 else { return nil }
        // Older bridges had no optional diagnostic field. Keep persisting
        // their scoped acknowledged ID, without assigning a modern cause.
        guard !noteSaveIssuePresent || admittedNoteSaveIssue(for: kind) == .readbackUnconfirmed
        else { return nil }
        return id
    }

    private func isInlineSaveReceipt(for kind: String) -> Bool {
        (kind == "save_text" || kind == "save_link") && deleteResults == nil && tagResults == nil && !noteSaveIssuePresent
    }

    func admittedInlineSaveIssue(for kind: String) -> CloudFavoriteInlineSaveIssue? {
        guard isInlineSaveReceipt(for: kind), let inlineSaveIssue, inlineSaveIssue.permits(outcome: outcome, id: id)
        else { return nil }
        return inlineSaveIssue
    }

    func retainableInlineSaveAcknowledgement(for kind: String) -> UInt32? {
        guard isInlineSaveReceipt(for: kind), outcome == .needsReview, let id, id > 0 else { return nil }
        // A legacy omitted field can preserve a verified ID, but an invalid
        // modern diagnostic cannot be interpreted as a legacy receipt.
        guard !inlineSaveIssuePresent || admittedInlineSaveIssue(for: kind) == .readbackUnconfirmed
        else { return nil }
        return id
    }
}

struct CloudFavoriteDeleteBatch {
    static let countRange = 2...10

    struct Target: Codable, Hashable, Identifiable {
        let id: UInt32
        let sequence: UInt32

        init(id: UInt32, sequence: UInt32) {
            self.id = id
            self.sequence = sequence
        }

        init(_ item: CloudFavorite) {
            self.init(id: item.id, sequence: item.sequence)
        }
    }

    struct DeletionResult: Decodable, Equatable, Identifiable {
        let id: UInt32
        let deleted: Bool
    }

    let account: String
    let targets: [Target]

    init?(account: String, targets: [Target]) {
        guard FavoriteContent.validIdentifier(account), Self.countRange.contains(targets.count) else { return nil }
        let ordered = targets.sorted { $0.id < $1.id }
        guard Self.valid(ordered) else { return nil }
        self.account = account
        self.targets = ordered
    }

    static func valid(_ targets: [Target]) -> Bool {
        countRange.contains(targets.count) && targets.allSatisfy { $0.id > 0 && $0.sequence > 0 } &&
            zip(targets, targets.dropFirst()).allSatisfy { $0.0.id < $0.1.id }
    }

    static func matches(_ results: [DeletionResult], targets: [Target]) -> Bool {
        valid(targets) && targets.count == results.count &&
            results.map(\.id).sorted() == targets.map(\.id)
    }
}

struct CloudFavoriteTagBatch {
    typealias Target = CloudFavoriteDeleteBatch.Target

    struct TagResult: Decodable, Equatable, Identifiable {
        enum Status: String, Decodable {
            case confirmed, unchanged, rejected
            case notSubmitted = "not_submitted"
            case needsReview = "needs_review"
        }

        let id: UInt32
        let status: Status
    }

    let account: String
    let targets: [Target]
    let tags: [String]

    @MainActor init?(account: String, targets: [Target], tags: [String]) {
        guard let batch = CloudFavoriteDeleteBatch(account: account, targets: targets),
              let normalized = Self.normalizedTags(tags) else { return nil }
        self.account = account
        self.targets = batch.targets
        self.tags = normalized
    }

    @MainActor static func normalizedTags(_ input: [String]) -> [String]? {
        guard input.count <= 256, let tags = FavoritesLibrary.cleanTags(input), !tags.isEmpty,
              CloudFavoriteTagIndex.validTags(tags), tags.allSatisfy({ tag in
                  !tag.unicodeScalars.contains { scalar in
                      scalar.properties.generalCategory == .control ||
                          [0x2c, 0xfeff, 0xff0c, 0xfffe, 0xffff].contains(scalar.value) ||
                          (0x2066...0x206f).contains(scalar.value)
                  }
              }) else { return nil }
        return tags
    }

    static func matches(_ results: [TagResult], targets: [Target]) -> Bool {
        CloudFavoriteDeleteBatch.valid(targets) && targets.count == results.count &&
            results.map(\.id).sorted() == targets.map(\.id)
    }

    static func validUncertainty(_ receipt: CloudFavoriteReceipt, targets: [Target]) -> Bool {
        guard receipt.outcome == .needsReview, receipt.id == nil, receipt.deleteResults == nil else { return false }
        guard let results = receipt.tagResults else { return true }
        return matches(results, targets: targets) && results.contains { $0.status == .needsReview }
    }
}

/// The exact reviewed text-only revision. Draft identifiers remain local.
struct CloudFavoriteTextNote: Sendable {
    static let maxBytes = 8 * 1024
    let account: String
    let draftID: UUID
    let revision: UUID
    let title: String
    let paragraphs: [String]

    init?(account: String, draftID: UUID, revision: UUID, title: String, paragraphs: [String]) {
        guard FavoriteContent.validIdentifier(account),
              FavoriteContent.validText(title, max: 256, empty: true),
              (1...64).contains(paragraphs.count),
              paragraphs.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        var remaining = Self.maxBytes - title.utf8.count
        for paragraph in paragraphs {
            guard FavoriteContent.validText(paragraph, max: remaining, empty: true) else { return nil }
            remaining -= paragraph.utf8.count
        }
        // Native text becomes HTML, so the raw UTF-8 cap is not by itself
        // enough to stay in the one-packet envelope. Charge both CR and LF
        // conservatively for line breaks; native normalizes CRLF to one break.
        let escapedUpperBound = ([title] + paragraphs).reduce(128) { count, paragraph in
            count + 7 + paragraph.utf8.reduce(0) { size, byte in
                switch byte {
                case 10, 13, 38: size + 5
                case 60, 62: size + 4
                default: size + 1
                }
            }
        }
        guard escapedUpperBound <= (32 * 1024 - 16) else { return nil }
        self.account = account
        self.draftID = draftID
        self.revision = revision
        self.title = title
        self.paragraphs = paragraphs
    }
}

/// Admission for opaque PDF bytes; neither the file's contents nor its
/// basename are interpreted as a URL, markup, path, or executable action.
enum FavoriteNotePDF {
    static let minBytes = 256
    static let maxBytes = 24 * 1024 * 1024
    static let endMarker = Array("%%EOF".utf8)

    static func validName(_ name: String) -> Bool {
        guard (5...240).contains(name.utf8.count), name.lowercased().hasSuffix(".pdf"),
              let first = name.unicodeScalars.first, let last = name.unicodeScalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace else { return false }
        return !name.unicodeScalars.contains { scalar in
            let value = scalar.value
            return scalar.properties.generalCategory == .control || [0x2f, 0x5c, 0x3a, 0x061c, 0x200e, 0x200f].contains(value) ||
                (0x202a...0x202e).contains(value) || (0x2066...0x2069).contains(value)
        }
    }

    static func isASCIIWhitespace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

    static func validHeader(_ data: Data) -> Bool {
        let header = Array(data.prefix(9))
        guard header.count == 9, header.prefix(5).elementsEqual("%PDF-".utf8),
              header[8] == 10 || header[8] == 13 else { return false }
        return (header[5] == 49 && header[6] == 46 && (48...55).contains(header[7])) ||
            (header[5] == 50 && header[6] == 46 && header[7] == 48)
    }

    static func validEnvelope(_ data: Data) -> Bool {
        guard (minBytes...maxBytes).contains(data.count), validHeader(data),
              let last = data.lastIndex(where: { !isASCIIWhitespace($0) }) else { return false }
        return data[...last].suffix(endMarker.count).elementsEqual(endMarker)
    }
}

/// Only the source identity and exact server version persist in the draft.
struct CloudFavoriteLocationReference: Codable, Hashable, Sendable {
    let id: UInt32
    let sequence: UInt32

    var valid: Bool { id > 0 && sequence > 0 }
}

/// Ephemeral confirmed account/source binding. Preview metadata is never
/// encoded in the mixed request, the draft store, or the write journal.
struct CloudFavoriteLocationCopy: Equatable, Sendable {
    let account: String
    let reference: CloudFavoriteLocationReference
    let revision: String
    let location: CloudFavoriteNoteBody.Location

    init?(account: String, reference: CloudFavoriteLocationReference, record: CloudFavoriteRecord) {
        guard FavoriteContent.validIdentifier(account), reference.valid, record.valid, !record.deleted,
              record.id == reference.id, record.sequence == reference.sequence,
              let revision = record.locationCopyRevision, CloudFavoriteNoteBody.validRevision(revision),
              let reported = record.rich.location, let location = CloudFavoriteNoteBody.Location(reported: reported)
        else { return nil }
        self.account = account
        self.reference = reference
        self.revision = revision
        self.location = location
    }
}

/// A local draft's exact upload format, or a format requiring a reviewed copy.
enum CloudFavoriteNoteUploadAssetFormat: Sendable {
    case exact(CloudFavoriteMixedNote.Format), compatibleImage, compatibleVideo

    static let maxCompatibilitySourceBytes = 256 * 1024 * 1024

    init?(extension suffix: String, kind: CloudFavoriteNoteMedia.Kind) {
        if let format = CloudFavoriteMixedNote.Format(extension: suffix, kind: kind) {
            self = .exact(format)
            return
        }
        switch (suffix, kind) {
        case ("heic", .image), ("heif", .image): self = .compatibleImage
        case ("mov", .video), ("m4v", .video): self = .compatibleVideo
        default: return nil
        }
    }

    var wireFormat: CloudFavoriteMixedNote.Format {
        switch self {
        case .exact(let format): format
        case .compatibleImage: .jpg
        case .compatibleVideo: .mp4
        }
    }

    var requiresCompatibilityCopy: Bool {
        if case .exact = self { return false }
        return true
    }

    func isPermittedSourceSize(_ count: Int) -> Bool {
        let maximum: Int
        switch self {
        case .exact(let format): maximum = Int(format.kind.maxBytes)
        case .compatibleImage: maximum = 25 * 1024 * 1024
        case .compatibleVideo: maximum = 128 * 1024 * 1024
        }
        return count > 0 && count <= maximum
    }
}

/// Reviewed mixed note, with ordered indices into this one submission's
/// bounded memory. Raw asset bytes never enter the durable operation journal.
struct CloudFavoriteMixedNote: Sendable {
    static let maxAssets = 16
    static let maxThumbnailBytes = 256 * 1024
    static let maxMediaBytes = 64 * 1024 * 1024

    enum Format: String, Sendable {
        case jpg, png, mp4
        var kind: CloudFavoriteNoteMedia.Kind { self == .mp4 ? .video : .image }

        init?(extension suffix: String, kind: CloudFavoriteNoteMedia.Kind) {
            switch (suffix, kind) {
            case ("jpg", .image), ("jpeg", .image): self = .jpg
            case ("png", .image): self = .png
            case ("mp4", .video): self = .mp4
            default: return nil
            }
        }
    }

    enum Block: Sendable {
        case text(String)
        case todo(text: String, checked: Bool)
        case divider
        case link(text: String, address: String)
        case location(CloudFavoriteLocationCopy)
        case asset(Format, original: Int, thumbnail: Int)
        case file(name: String, original: Int)

        var payload: [String: Any] {
            switch self {
            case .text(let value): ["kind": "text", "text": value]
            case .todo(let text, let checked): ["kind": "todo", "text": text, "checked": checked]
            case .divider: ["kind": "divider"]
            case .link(let text, let address): ["kind": "link", "text": text, "address": address]
            case .location(let copy):
                ["kind": "location", "id": copy.reference.id, "sequence": copy.reference.sequence,
                 "location_revision": copy.revision]
            case .asset(let format, let original, let thumbnail):
                ["kind": format.kind.rawValue, "format": format.rawValue, "original": original, "thumbnail": thumbnail]
            case .file(let name, let original):
                ["kind": "file", "format": "pdf", "name": name, "original": original]
            }
        }
    }

    let account: String
    let draftID: UUID
    let revision: UUID
    let title: String
    let blocks: [Block]
    let media: [Data]

    init?(account: String, draftID: UUID, revision: UUID, title: String, blocks: [Block], media: [Data]) {
        guard FavoriteContent.validIdentifier(account), (1...64).contains(blocks.count),
              media.count <= Self.maxAssets * 2 else { return nil }
        let paragraphs = blocks.compactMap { block -> String? in
            switch block {
            case .text(let text), .todo(let text, _), .link(let text, _): text
            default: nil
            }
        }
        guard Self.validText(title: title, paragraphs: paragraphs) else { return nil }
        var nextBuffer = 0
        var attachmentCount = 0
        var totalBytes = 0
        var linkBytes = 0
        var hasStructure = false
        for block in blocks {
            switch block {
            case .text:
                continue
            case .todo(let text, _):
                guard FavoriteNoteStructure.validTodo(text) else { return nil }
                hasStructure = true
                continue
            case .divider:
                hasStructure = true
                continue
            case .link(let text, let address):
                guard FavoriteNoteWebLink.validLabel(text), FavoriteNoteWebLink.address(address) != nil else { return nil }
                linkBytes += address.utf8.count
                guard linkBytes <= FavoriteNoteWebLink.maxTotalAddressBytes else { return nil }
                hasStructure = true
                continue
            case .location(let copy):
                guard copy.account == account, copy.reference.valid,
                      CloudFavoriteNoteBody.validRevision(copy.revision), copy.location.valid else { return nil }
                hasStructure = true
            case .asset(let format, let original, let thumbnail):
                guard original == nextBuffer, thumbnail == nextBuffer + 1, media.indices.contains(thumbnail),
                      (1...Int(format.kind.maxBytes)).contains(media[original].count),
                      (1...Self.maxThumbnailBytes).contains(media[thumbnail].count) else { return nil }
                totalBytes += media[original].count + media[thumbnail].count
                nextBuffer += 2
            case .file(let name, let original):
                guard original == nextBuffer, media.indices.contains(original),
                      FavoriteNotePDF.validName(name), FavoriteNotePDF.validEnvelope(media[original])
                else { return nil }
                totalBytes += media[original].count
                nextBuffer += 1
            }
            attachmentCount += 1
            guard attachmentCount <= Self.maxAssets, totalBytes <= Self.maxMediaBytes else { return nil }
        }
        let authoredBytes = title.utf8.count + paragraphs.reduce(0) { $0 + $1.utf8.count } + linkBytes
        guard nextBuffer == media.count, hasStructure || attachmentCount > 0,
              authoredBytes <= CloudFavoriteTextNote.maxBytes else { return nil }
        self.account = account
        self.draftID = draftID
        self.revision = revision
        self.title = title
        self.blocks = blocks
        self.media = media
    }

    /// The mixed route requires a verified attachment or structured block.
    /// Validate only the text that was supplied.
    static func validText(title: String, paragraphs: [String]) -> Bool {
        guard FavoriteContent.validText(title, max: 256, empty: true), paragraphs.count <= 64 else { return false }
        var remaining = CloudFavoriteTextNote.maxBytes - title.utf8.count
        for text in paragraphs {
            guard FavoriteContent.validText(text, max: remaining, empty: true) else { return false }
            remaining -= text.utf8.count
        }
        // Account for generated object elements and worst-case text escaping
        // before handing off to the native single-packet HTML builder.
        let expanded = ([title] + paragraphs).reduce(4_096) { count, text in
            count + 7 + text.utf8.reduce(0) { size, byte in
                switch byte {
                case 10, 13, 38: size + 5
                case 60, 62: size + 4
                default: size + 1
                }
            }
        }
        return expanded <= (32 * 1024 - 16)
    }
}

/// Immutable, explicitly reviewed text replacements. The digest binds only
/// this readable cloud body and is never persisted in the local journal.
struct CloudFavoriteNoteEdit {
    struct Replacement: Equatable {
        let block: UInt8
        let text: String
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let replacements: [Replacement]

    init?(account: String, body: CloudFavoriteNoteBody, updated: [UInt8: String]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.editRevision, let admitted = body.admittedEditableIndices,
              (1...64).contains(updated.count), Set(updated.keys).isSubset(of: Set(admitted)) else { return nil }
        let mayClearParagraph = !body.requiresNonblankTextReplacements
        var remaining = CloudFavoriteTextNote.maxBytes
        var replacements: [Replacement] = []
        for index in updated.keys.sorted() {
            guard let text = updated[index], case .text(let current) = body.blocks[Int(index)] else { return nil }
            guard !text.utf8.elementsEqual(current.utf8) else { continue }
            // Replacing words in a structured note cannot remove its
            // paragraph. Deletion belongs to the separate structure editor.
            guard FavoriteContent.validText(text, max: remaining, empty: mayClearParagraph) else { return nil }
            remaining -= text.utf8.count
            replacements.append(.init(block: index, text: text))
        }
        guard !replacements.isEmpty, body.blocks.enumerated().contains(where: { index, block in
            guard let current = block.retainedText else { return false }
            return !(updated[UInt8(index)] ?? current).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return nil }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.replacements = replacements
    }
}

/// Exact advertised checklist updates. Only changed, explicitly authorized
/// labels are included, not the rest of the authenticated note body.
struct CloudFavoriteNoteTodoEdit {
    struct Update: Equatable {
        let block: UInt8
        let checked: Bool
        let text: String?

        init(block: UInt8, checked: Bool, text: String? = nil) {
            self.block = block
            self.checked = checked
            self.text = text
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.block == rhs.block, lhs.checked == rhs.checked else { return false }
            if let a = lhs.text, let b = rhs.text { return a.utf8.elementsEqual(b.utf8) }
            return lhs.text == nil && rhs.text == nil
        }
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let updates: [Update]

    init?(account: String, body: CloudFavoriteNoteBody, updated: [UInt8: Bool], updatedText: [UInt8: String] = [:]) {
        let requested = Set(updated.keys).union(updatedText.keys)
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedTodoRevision, let admitted = body.admittedTodoIndices,
              (1...64).contains(requested.count), requested.isSubset(of: Set(admitted)),
              Set(updatedText.keys).isSubset(of: Set(body.admittedTodoTextIndices ?? [])) else { return nil }
        var changes: [Update] = []
        var remaining = FavoriteNoteStructure.maxTaskBytes
        var textDelta = 0
        for index in admitted where requested.contains(index) {
            guard case .todo(let original, let previous) = body.blocks[Int(index)] else { return nil }
            let checked = updated[index] ?? previous
            var text: String?
            if let proposed = updatedText[index], !proposed.utf8.elementsEqual(original.utf8) {
                guard FavoriteNoteStructure.validTodo(proposed, maximum: remaining) else { return nil }
                remaining -= proposed.utf8.count
                textDelta += proposed.utf8.count - original.utf8.count
                text = proposed
            }
            if previous != checked || text != nil { changes.append(.init(block: index, checked: checked, text: text)) }
        }
        guard !changes.isEmpty else { return nil }
        if textDelta > 0 {
            let originalBytes = body.blocks.reduce(0) { bytes, block in
                switch block {
                case .text(let text), .todo(let text, _): bytes + text.utf8.count
                case .linkedText(let runs): runs.reduce(bytes) { $0 + $1.text.utf8.count }
                default: bytes
                }
            }
            guard originalBytes + textDelta <= 64 * 1024 else { return nil }
        }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.updates = changes
    }
}

/// Exact-version, changed-only label and address replacements for native
/// admitted links. Positions are in the frozen linked paragraph projection.
struct CloudFavoriteNoteLinkEdit {
    typealias Slot = CloudFavoriteNoteBody.LinkSlot

    struct Value: Equatable {
        let text: String
        let address: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text.utf8.elementsEqual(rhs.text.utf8) && lhs.address.utf8.elementsEqual(rhs.address.utf8)
        }
    }

    struct Update: Equatable {
        let slot: Slot
        let value: Value
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let updates: [Update]

    init?(account: String, body: CloudFavoriteNoteBody, updated: [Slot: Value]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedLinkRevision, let admitted = body.admittedLinkSlots,
              (1...FavoriteNoteWebLink.maxLinks).contains(updated.count),
              Set(updated.keys).isSubset(of: Set(admitted)) else { return nil }
        var changed: [Update] = []
        for slot in admitted {
            guard let input = updated[slot] else { continue }
            guard FavoriteNoteWebLink.validLabel(input.text), let url = FavoriteNoteWebLink.address(input.address),
                  let original = body.linkRun(at: slot), let oldAddress = original.address else { return nil }
            let previous = Value(text: original.text, address: oldAddress)
            let effective = Value(text: input.text, address: input.address.utf8.elementsEqual(oldAddress.utf8) ?
                                  oldAddress : url.absoluteString)
            if effective != previous { changed.append(.init(slot: slot, value: effective)) }
        }
        let changedBytes = changed.reduce(0) { $0 + $1.value.text.utf8.count + $1.value.address.utf8.count }
        guard !changed.isEmpty, changedBytes <= CloudFavoriteTextNote.maxBytes else { return nil }
        let addresses = Dictionary(uniqueKeysWithValues: changed.map { ($0.slot, $0.value.address) })
        var finalAddressBytes = 0
        for (index, block) in body.blocks.enumerated() {
            guard case .linkedText(let runs) = block else { continue }
            for (runIndex, run) in runs.enumerated() {
                finalAddressBytes += (addresses[.init(block: index, run: runIndex)] ?? run.address)?.utf8.count ?? 0
            }
        }
        guard finalAddressBytes <= FavoriteNoteWebLink.maxTotalAddressBytes else { return nil }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.updates = changed
    }
}

/// Independent structure-only change. Existing anchors can be removed by
/// exact offered slot; every new link is a fresh paragraph at the end.
struct CloudFavoriteNoteLinkStructureEdit {
    typealias Value = CloudFavoriteNoteLinkEdit.Value
    typealias Slot = CloudFavoriteNoteBody.LinkSlot

    struct Removal: Equatable {
        let slot: Slot
        let keepText: Bool
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let additions: [Value]
    let removals: [Removal]

    init?(account: String, body: CloudFavoriteNoteBody, additions proposed: [Value], removals selected: [Slot: Bool]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedLinkStructureRevision,
              (1...FavoriteNoteWebLink.maxLinks).contains(proposed.count + selected.count),
              proposed.isEmpty || body.admitsLinkAppend else { return nil }
        let allowed = Set(body.admittedLinkRemovalSlots ?? [])
        guard Set(selected.keys).isSubset(of: allowed) else { return nil }
        var additions: [Value] = []
        var authoredBytes = 0
        for entry in proposed {
            guard FavoriteNoteWebLink.validLabel(entry.text),
                  entry.text.unicodeScalars.first?.properties.isWhitespace == false,
                  entry.text.unicodeScalars.last?.properties.isWhitespace == false,
                  let address = FavoriteNoteWebLink.address(entry.address) else { return nil }
            let actual = address.absoluteString
            authoredBytes += entry.text.utf8.count + actual.utf8.count
            guard authoredBytes <= CloudFavoriteTextNote.maxBytes else { return nil }
            additions.append(.init(text: entry.text, address: actual))
        }

        var finalBlocks = body.blocks.count + additions.count
        var finalLinks = additions.count
        var addressBytes = additions.reduce(0) { $0 + $1.address.utf8.count }
        var textBytes = additions.reduce(0) { $0 + $1.text.utf8.count }
        var hasSummary = !additions.isEmpty
        var hasMediaContent = false
        for (blockIndex, block) in body.blocks.enumerated() {
            switch block {
            case .linkedText(let runs):
                var projected = ""
                var changed = false
                for (runIndex, run) in runs.enumerated() {
                    if let keep = selected[.init(block: blockIndex, run: runIndex)] {
                        changed = true
                        if keep { projected += run.text }
                    } else {
                        projected += run.text
                        if let address = run.address {
                            finalLinks += 1
                            addressBytes += address.utf8.count
                        }
                    }
                }
                let visible = !projected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if changed && !visible { finalBlocks -= 1 }
                else { textBytes += projected.utf8.count }
                hasSummary = hasSummary || visible
            case .text(let text), .todo(let text, _):
                textBytes += text.utf8.count
                hasSummary = hasSummary || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .image, .video, .location, .attachment:
                hasMediaContent = true
            case .divider:
                break
            }
        }
        // Rich link structure changes cannot leave an empty summary. A
        // nonblank retained task supplies text without changing its state.
        guard hasSummary || (!body.hasStructuralBlocks && hasMediaContent),
              (1...64).contains(finalBlocks), finalLinks <= FavoriteNoteWebLink.maxLinks,
              addressBytes <= FavoriteNoteWebLink.maxTotalAddressBytes, textBytes <= 64 * 1024 else { return nil }

        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.additions = additions
        self.removals = selected.keys.sorted().compactMap { slot in
            selected[slot].map { .init(slot: slot, keepText: $0) }
        }
    }
}

/// A reviewed structure edit to one version. Insertions reference the
/// original body, including an append slot at the original block count.
struct CloudFavoriteNoteParagraphEdit: Equatable {
    static let maxChanges = 16

    struct Insertion: Equatable {
        let before: UInt8
        let text: String
    }

    struct PlannedBlock: Equatable {
        let existing: UInt8?
        let block: CloudFavoriteNoteBody.Block
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let insertions: [Insertion]
    let removals: [UInt8]
    let planned: [PlannedBlock]

    init?(account: String, body: CloudFavoriteNoteBody, insertions proposed: [Insertion], removals: [UInt8]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedParagraphRevision, (1...Self.maxChanges).contains(proposed.count + removals.count),
              proposed.isEmpty || body.admitsParagraphInsertion,
              zip(proposed, proposed.dropFirst()).allSatisfy({ $0.0.before <= $0.1.before }),
              zip(removals, removals.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              Set(removals).isSubset(of: Set(body.admittedParagraphRemovals ?? [])),
              (1...64).contains(body.blocks.count + proposed.count - removals.count) else { return nil }
        var authoredRemaining = CloudFavoriteTextNote.maxBytes
        var projectedInsertions: [(before: UInt8, block: CloudFavoriteNoteBody.Block)] = []
        for insertion in proposed {
            let remaining = insertion.text.utf8.count
            guard Int(insertion.before) <= body.blocks.count,
                  remaining <= authoredRemaining, let projected = Self.projectedText(insertion.text)
            else { return nil }
            authoredRemaining -= remaining
            projectedInsertions.append((insertion.before, .text(projected)))
        }
        guard let planned = Self.project(blocks: body.blocks, insertions: projectedInsertions, removals: removals,
                                         allowsStructural: false) else { return nil }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.insertions = proposed
        self.removals = removals
        self.planned = planned
    }

    fileprivate static func project(blocks: [CloudFavoriteNoteBody.Block],
                                    insertions: [(before: UInt8, block: CloudFavoriteNoteBody.Block)],
                                    removals: [UInt8], allowsStructural: Bool,
                                    canonicalDividers: Set<UInt8> = []) -> [PlannedBlock]? {
        let removed = Set(removals)
        var planned: [PlannedBlock] = []
        var next = 0
        for index in 0...blocks.count {
            while next < insertions.count, Int(insertions[next].before) == index {
                planned.append(.init(existing: nil, block: insertions[next].block))
                next += 1
            }
            if blocks.indices.contains(index), !removed.contains(UInt8(index)) {
                planned.append(.init(existing: UInt8(index), block: blocks[index]))
            }
        }
        var textBytes = 0
        var hasContent = false
        for row in planned {
            switch row.block {
            case .text, .linkedText:
                guard let text = row.block.retainedText else { return nil }
                textBytes += text.utf8.count
                hasContent = hasContent || text.unicodeScalars.contains { !$0.properties.isWhitespace }
            case .image, .video, .location: hasContent = true
            case .attachment(let attachment): hasContent = hasContent || attachment.isLayoutPDF
            case .todo(let label, _):
                guard allowsStructural else { return nil }
                textBytes += label.utf8.count
                hasContent = hasContent || label.unicodeScalars.contains { !$0.properties.isWhitespace }
            case .divider:
                guard allowsStructural else { return nil }
                hasContent = hasContent || (row.existing.map(canonicalDividers.contains) ?? true)
            }
        }
        guard hasContent, textBytes <= 64 * 1024 else { return nil }
        return planned
    }

    fileprivate static func projectedText(_ authored: String) -> String? {
        let normalized = authored.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let scalars = normalized.unicodeScalars
        guard !scalars.contains(where: { ($0.value < 32 && ![9, 10].contains($0.value)) ||
                                         [0xfffe, 0xffff].contains($0.value) }),
              let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { return nil }
        let projected = scalars[first...last]
        guard !projected.contains(where: { scalar in
            (scalar.properties.generalCategory == .control && ![9, 10].contains(scalar.value)) ||
                [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
                (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }) else { return nil }
        return String(projected)
    }
}

/// Only the native-approved typed blocks may be inserted or removed. The
/// retained projection is for confirmation; it is never transmitted as HTML.
struct CloudFavoriteNoteBlockEdit: Equatable {
    enum Kind: String, CaseIterable { case text, todo, divider }

    enum Value: Equatable {
        case text(String)
        case todo(text: String, checked: Bool)
        case divider

        var kind: Kind {
            switch self {
            case .text: .text
            case .todo: .todo
            case .divider: .divider
            }
        }

        var authoredBytes: Int {
            switch self {
            case .text(let text), .todo(let text, _): text.utf8.count
            case .divider: 0
            }
        }

        var projection: CloudFavoriteNoteBody.Block? {
            switch self {
            case .text(let text): return CloudFavoriteNoteParagraphEdit.projectedText(text).map(CloudFavoriteNoteBody.Block.text)
            case .todo(let text, let checked):
                guard FavoriteNoteStructure.validTodo(text),
                      CloudFavoriteNoteParagraphEdit.projectedText(text) != nil,
                      !text.unicodeScalars.contains(where: { (0x2066...0x206f).contains($0.value) }) else { return nil }
                return .todo(text: text, checked: checked)
            case .divider: return .divider
            }
        }
    }

    struct Insertion: Equatable {
        let before: UInt8
        let value: Value

        var payload: [String: Any] {
            var result: [String: Any] = ["before": Int(before), "kind": value.kind.rawValue]
            switch value {
            case .text(let text): result["text"] = text
            case .todo(let text, let checked): result["text"] = text; result["checked"] = checked
            case .divider: break
            }
            return result
        }
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let insertions: [Insertion]
    let removals: [UInt8]
    let planned: [CloudFavoriteNoteParagraphEdit.PlannedBlock]

    init?(account: String, body: CloudFavoriteNoteBody, insertions: [Insertion], removals: [UInt8]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedBlockRevision,
              (1...CloudFavoriteNoteParagraphEdit.maxChanges).contains(insertions.count + removals.count),
              zip(insertions, insertions.dropFirst()).allSatisfy({ $0.0.before <= $0.1.before }),
              zip(removals, removals.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              Set(removals).isSubset(of: Set(body.admittedBlockRemovals ?? [])),
              (1...64).contains(body.blocks.count + insertions.count - removals.count) else { return nil }
        let allowed = Set(body.admittedBlockInsertionKinds)
        var remaining = CloudFavoriteTextNote.maxBytes
        var projections: [(before: UInt8, block: CloudFavoriteNoteBody.Block)] = []
        for insertion in insertions {
            let authoredBytes = insertion.value.authoredBytes
            guard Int(insertion.before) <= body.blocks.count, allowed.contains(insertion.value.kind),
                  authoredBytes <= remaining, let block = insertion.value.projection else { return nil }
            remaining -= authoredBytes
            projections.append((insertion.before, block))
        }
        guard let planned = CloudFavoriteNoteParagraphEdit.project(blocks: body.blocks, insertions: projections,
            removals: removals, allowsStructural: true, canonicalDividers: Set(body.admittedBlockRemovals ?? []))
        else { return nil }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.insertions = insertions
        self.removals = removals
        self.planned = planned
    }
}

/// Version-bound ordered layout. Existing blocks refer to their zero-based
/// positions in the fetched body, not to remote storage handles or URLs.
struct CloudFavoriteNoteAssetEdit {
    enum Block: Equatable {
        case existing(UInt8)
        case asset(CloudFavoriteMixedNote.Format, original: Int, thumbnail: Int)
        case file(name: String, original: Int)
        case location(CloudFavoriteLocationCopy)

        var payload: [String: Any] {
            switch self {
            case .existing(let index): ["kind": "existing", "block": Int(index)]
            case .asset(let format, let original, let thumbnail):
                CloudFavoriteMixedNote.Block.asset(format, original: original, thumbnail: thumbnail).payload
            case .file(let name, let original):
                CloudFavoriteMixedNote.Block.file(name: name, original: original).payload
            case .location(let copy):
                CloudFavoriteMixedNote.Block.location(copy).payload
            }
        }
    }

    let account: String
    let id: UInt32
    let sequence: UInt32
    let revision: String
    let layout: [Block]
    let media: [Data]

    private static func isLayoutAnchor(_ block: CloudFavoriteNoteBody.Block) -> Bool {
        switch block {
        case .text, .linkedText, .todo, .divider: true
        default: false
        }
    }

    init?(account: String, body: CloudFavoriteNoteBody, layout: [Block], media: [Data]) {
        guard FavoriteContent.validIdentifier(account), body.matches(id: body.id, sequence: body.sequence),
              let revision = body.admittedMediaLayoutRevision, (1...64).contains(layout.count),
              media.count <= CloudFavoriteMixedNote.maxAssets * 2,
              layout != body.blocks.indices.map({ .existing(UInt8($0)) }) else { return nil }
        let originalAnchors = body.blocks.indices.filter { Self.isLayoutAnchor(body.blocks[$0]) }.map(UInt8.init)
        var retainedAnchors: [UInt8] = []
        var seen = Set<UInt8>()
        var nextMedia = 0
        var resources = 0
        var total = 0
        for block in layout {
            switch block {
            case .existing(let index):
                guard body.blocks.indices.contains(Int(index)), seen.insert(index).inserted else { return nil }
                let existing = body.blocks[Int(index)]
                if Self.isLayoutAnchor(existing) {
                    retainedAnchors.append(index)
                    continue
                }
                switch existing {
                case .image, .video, .location:
                    break
                case .attachment(let attachment):
                    guard attachment.isLayoutPDF else { return nil }
                default: return nil
                }
            case .asset(let format, let original, let thumbnail):
                guard original == nextMedia, thumbnail == nextMedia + 1, media.indices.contains(thumbnail),
                      (1...Int(format.kind.maxBytes)).contains(media[original].count),
                      (1...CloudFavoriteMixedNote.maxThumbnailBytes).contains(media[thumbnail].count)
                else { return nil }
                total += media[original].count + media[thumbnail].count
                nextMedia += 2
            case .file(let name, let original):
                guard original == nextMedia, media.indices.contains(original),
                      FavoriteNotePDF.validName(name), FavoriteNotePDF.validEnvelope(media[original])
                else { return nil }
                total += media[original].count
                nextMedia += 1
            case .location(let copy):
                guard copy.account == account, copy.reference.valid, copy.location.valid,
                      CloudFavoriteNoteBody.validRevision(copy.revision) else { return nil }
            }
            resources += 1
            guard resources <= CloudFavoriteMixedNote.maxAssets, total <= CloudFavoriteMixedNote.maxMediaBytes else { return nil }
        }
        guard originalAnchors == retainedAnchors, nextMedia == media.count else { return nil }
        self.account = account
        self.id = body.id
        self.sequence = body.sequence
        self.revision = revision
        self.layout = layout
        self.media = media
    }
}

/// A reviewed copy of one authenticated regular chat visual original.
/// Provenance and bytes remain in memory and are independently checked by native.
struct CloudFavoriteChatVisual: Sendable {
    enum Direction: String, Sendable { case inbound, outbound }

    let account: String
    let thread: String
    let messageID: UInt64
    let direction: Direction
    let format: CloudFavoriteMixedNote.Format
    let sourcePacket: Data
    let sourceSHA256: String
    let original: Data
    let thumbnail: Data

    init?(account: String, thread: String, messageID: UInt64, direction: Direction,
          format: CloudFavoriteMixedNote.Format, sourcePacket: Data, sourceSHA256: String,
          original: Data, thumbnail: Data) {
        guard Self.validNativePeer(account), Self.validNativePeer(thread), account != thread,
              (1...UInt64(Int64.max)).contains(messageID), (1...24 * 1024).contains(sourcePacket.count),
              CloudFavoriteNoteBody.validRevision(sourceSHA256),
              (1...Int(format.kind.maxBytes)).contains(original.count),
              (1...CloudFavoriteMixedNote.maxThumbnailBytes).contains(thumbnail.count),
              thumbnail.starts(with: [0xff, 0xd8, 0xff]), thumbnail.suffix(2).elementsEqual([0xff, 0xd9])
        else { return nil }
        let validFormat: Bool
        switch format {
        case .jpg:
            validFormat = original.starts(with: [0xff, 0xd8, 0xff]) && original.suffix(2).elementsEqual([0xff, 0xd9])
        case .png:
            validFormat = original.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        case .mp4:
            validFormat = CloudFavoriteNoteMedia.validMP4Header(Array(original.prefix(512))[...])
        }
        guard validFormat, SHA256.hash(data: original).map({ String(format: "%02x", $0) }).joined() == sourceSHA256 else { return nil }
        self.account = account
        self.thread = thread
        self.messageID = messageID
        self.direction = direction
        self.format = format
        self.sourcePacket = sourcePacket
        self.sourceSHA256 = sourceSHA256
        self.original = original
        self.thumbnail = thumbnail
    }

    static func validNativePeer(_ value: String) -> Bool {
        guard value.hasPrefix("wxid_"), (6...69).contains(value.utf8.count) else { return false }
        return value.utf8.dropFirst(5).allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
        }
    }
}

enum CloudFavoriteCommand {
    case saveText(String)
    case saveNote(CloudFavoriteTextNote)
    case saveMixedNote(CloudFavoriteMixedNote)
    case saveChatVisual(CloudFavoriteChatVisual)
    case editNote(CloudFavoriteNoteEdit)
    case editNoteTodos(CloudFavoriteNoteTodoEdit)
    case editNoteLinks(CloudFavoriteNoteLinkEdit)
    case editNoteLinkStructure(CloudFavoriteNoteLinkStructureEdit)
    case editNoteParagraphs(CloudFavoriteNoteParagraphEdit)
    case editNoteBlocks(CloudFavoriteNoteBlockEdit)
    case editNoteAssets(CloudFavoriteNoteAssetEdit)
    case saveLink(title: String, address: String)
    case editLink(id: UInt32, sequence: UInt32, title: String, address: String)
    case tags(id: UInt32, sequence: UInt32, values: [String])
    case editText(id: UInt32, sequence: UInt32, text: String)
    case delete(id: UInt32, sequence: UInt32)
    case deleteBatch(CloudFavoriteDeleteBatch)
    case addTagsBatch(CloudFavoriteTagBatch)

    var kind: String {
        switch self {
        case .saveText: "save_text"
        case .saveNote: "save_note"
        case .saveMixedNote: "save_mixed_note"
        case .saveChatVisual: "save_chat_visual"
        case .editNote: "edit_note"
        case .editNoteTodos: "edit_note_todos"
        case .editNoteLinks: "edit_note_links"
        case .editNoteLinkStructure: "edit_note_link_structure"
        case .editNoteParagraphs: "edit_note_paragraphs"
        case .editNoteBlocks: "edit_note_blocks"
        case .editNoteAssets: "edit_note_assets"
        case .saveLink: "save_link"
        case .editLink: "edit_link"
        case .tags: "tags"
        case .editText: "edit_text"
        case .delete: "delete"
        case .deleteBatch: "delete_batch"
        case .addTagsBatch: "add_tags_batch"
        }
    }

    var expectedID: UInt32? {
        switch self {
        case .saveText, .saveLink, .saveNote, .saveMixedNote, .saveChatVisual, .deleteBatch, .addTagsBatch: nil
        case .editNote(let edit): edit.id
        case .editNoteTodos(let edit): edit.id
        case .editNoteLinks(let edit): edit.id
        case .editNoteLinkStructure(let edit): edit.id
        case .editNoteParagraphs(let edit): edit.id
        case .editNoteBlocks(let edit): edit.id
        case .editNoteAssets(let edit): edit.id
        case .editLink(let id, _, _, _): id
        case .tags(let id, _, _), .editText(let id, _, _), .delete(let id, _): id
        }
    }

    var note: (account: String, draftID: UUID, revision: UUID)? {
        switch self {
        case .saveNote(let note): (note.account, note.draftID, note.revision)
        case .saveMixedNote(let note): (note.account, note.draftID, note.revision)
        default: nil
        }
    }

    var noteEdit: (account: String, id: UInt32, sequence: UInt32)? {
        switch self {
        case .editNote(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteTodos(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteLinks(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteLinkStructure(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteParagraphs(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteBlocks(let edit): (edit.account, edit.id, edit.sequence)
        case .editNoteAssets(let edit): (edit.account, edit.id, edit.sequence)
        default: nil
        }
    }

    /// Nil selects the JSON-only endpoint; an empty array still uses the
    /// descriptor-free mixed endpoint for a reorder or removal-only edit.
    var binaryMedia: [Data]? {
        switch self {
        case .saveMixedNote(let note): note.media
        case .saveChatVisual(let asset): [asset.original, asset.thumbnail]
        case .editNoteAssets(let edit): edit.media
        default: nil
        }
    }

    var batchDelete: CloudFavoriteDeleteBatch? {
        if case .deleteBatch(let batch) = self { return batch }
        return nil
    }

    var batchTags: CloudFavoriteTagBatch? {
        if case .addTagsBatch(let batch) = self { return batch }
        return nil
    }

    var chatVisual: CloudFavoriteChatVisual? {
        if case .saveChatVisual(let asset) = self { return asset }
        return nil
    }

    var scopedAccount: String? { chatVisual?.account ?? batchTags?.account ?? batchDelete?.account ?? note?.account ?? noteEdit?.account }

    func payload(operation: UUID) -> [String: Any] {
        let token = operation.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var value: [String: Any] = ["kind": kind, "operation": token]
        switch self {
        case .saveText(let text): value["text"] = text
        case .saveNote(let note):
            value["title"] = note.title; value["paragraphs"] = note.paragraphs
        case .saveMixedNote(let note):
            value["title"] = note.title; value["blocks"] = note.blocks.map(\.payload)
        case .saveChatVisual(let asset):
            value["thread"] = asset.thread
            value["message_id"] = String(asset.messageID)
            value["direction"] = asset.direction.rawValue
            value["format"] = asset.format.rawValue
            value["source_packet"] = asset.sourcePacket.base64EncodedString()
            value["source_sha256"] = asset.sourceSHA256
        case .editNote(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["replacements"] = edit.replacements.map { ["block": Int($0.block), "text": $0.text] }
        case .editNoteTodos(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["todo_updates"] = edit.updates.map { update -> [String: Any] in
                var row: [String: Any] = ["block": Int(update.block), "checked": update.checked]
                if let text = update.text { row["text"] = text }
                return row
            }
        case .editNoteLinks(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["link_updates"] = edit.updates.map {
                ["block": $0.slot.block, "run": $0.slot.run, "text": $0.value.text, "address": $0.value.address]
            }
        case .editNoteLinkStructure(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["link_additions"] = edit.additions.map { ["text": $0.text, "address": $0.address] }
            value["link_removals"] = edit.removals.map {
                ["block": $0.slot.block, "run": $0.slot.run, "keep_text": $0.keepText]
            }
        case .editNoteParagraphs(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["paragraph_insertions"] = edit.insertions.map { ["before": Int($0.before), "text": $0.text] }
            value["paragraph_removals"] = edit.removals.map(Int.init)
        case .editNoteBlocks(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["block_insertions"] = edit.insertions.map(\.payload)
            value["block_removals"] = edit.removals.map(Int.init)
        case .editNoteAssets(let edit):
            value["id"] = edit.id; value["sequence"] = edit.sequence; value["edit_revision"] = edit.revision
            value["layout"] = edit.layout.map(\.payload)
        case .saveLink(let title, let address):
            value["title"] = title; value["address"] = address
        case .editLink(let id, let sequence, let title, let address):
            value["id"] = id; value["sequence"] = sequence; value["title"] = title; value["address"] = address
        case .tags(let id, let sequence, let tags):
            value["id"] = id; value["sequence"] = sequence; value["tags"] = tags
        case .editText(let id, let sequence, let text):
            value["id"] = id; value["sequence"] = sequence; value["text"] = text
        case .delete(let id, let sequence):
            value["id"] = id; value["sequence"] = sequence
        case .deleteBatch(let batch):
            value["targets"] = batch.targets.map { ["id": $0.id, "sequence": $0.sequence] }
        case .addTagsBatch(let batch):
            value["targets"] = batch.targets.map { ["id": $0.id, "sequence": $0.sequence] }
            value["tags"] = batch.tags
        }
        return value
    }
}

struct CloudFavoritesPage: Decodable {
    let key: String
    let more: Bool
    let changes: [CloudFavorite]
}

/// Read-only per-record metadata receipt. Its target is an exact copy of the
/// requested version; an uninspected row supplies no usable information.
struct CloudFavoriteTagIndex: Decodable {
    static let batchLimit = 20

    struct Target: Hashable {
        let id: UInt32
        let sequence: UInt32
    }

    struct Entry: Decodable {
        let id: UInt32
        let sequence: UInt32
        let inspected: Bool
        let tags: [String]?
        let createdAt: UInt32?
        let creationIndexed: Bool?
        let dateFallsBackToUpdate: Bool?
        let noteSearch: CloudFavoriteNoteSearchProjection?

        init(id: UInt32, sequence: UInt32, inspected: Bool, tags: [String]?, createdAt: UInt32? = nil,
             creationIndexed: Bool? = nil, dateFallsBackToUpdate: Bool? = nil,
             noteSearch: CloudFavoriteNoteSearchProjection? = nil) {
            self.id = id
            self.sequence = sequence
            self.inspected = inspected
            self.tags = tags
            self.createdAt = createdAt
            self.creationIndexed = creationIndexed
            self.dateFallsBackToUpdate = dateFallsBackToUpdate
            self.noteSearch = noteSearch
        }

        var target: Target { .init(id: id, sequence: sequence) }
        var valid: Bool {
            guard id > 0 else { return false }
            if !inspected {
                return tags == nil && createdAt == nil && creationIndexed == nil && dateFallsBackToUpdate == nil &&
                    noteSearch == nil
            }
            return sequence > 0 && (tags.map(CloudFavoriteTagIndex.validTags) ?? true) && (noteSearch?.valid ?? true) &&
                CloudFavorite.validDateProjection(inspected: creationIndexed, createdAt: createdAt,
                                                  fallback: dateFallsBackToUpdate)
        }
    }

    let entries: [Entry]

    static func validTargets(_ targets: [Target]) -> Bool {
        (1...batchLimit).contains(targets.count) && targets.allSatisfy { $0.id > 0 } &&
            Set(targets.map(\.id)).count == targets.count
    }

    static func validTags(_ tags: [String]) -> Bool {
        tags.count <= 12 && tags.allSatisfy { (1...80).contains($0.utf8.count) && validMetadataText($0) }
    }

    fileprivate static func validMetadataText(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, let last = text.unicodeScalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace else { return false }
        // Match the native parser's control and bidi exclusions without
        // treating all Unicode formatting characters as invalid text.
        return !text.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (scalar.properties.generalCategory == .control && ![9, 10, 13].contains(value)) ||
                [0x061c, 0x200e, 0x200f].contains(value) ||
                (0x202a...0x202e).contains(value) || (0x2066...0x2069).contains(value)
        }
    }

    func matches(_ targets: [Target]) -> Bool {
        Self.validTargets(targets) && entries.count == targets.count && entries.allSatisfy(\.valid) &&
            Set(entries.map(\.target)) == Set(targets)
    }
}

@MainActor
struct CloudFavoritesCache {
    enum Issue: Error {
        case damaged, invalidPage, changed, full, cursorLoop, continuationLimit
        case pendingWrite, noteAlreadyHandled, noteEditAlreadyHandled, chatVisualAlreadyHandled
    }
    enum NoteStatus: Equatable { case available, pending, confirmed, unresolved }

    struct NoteSubject: Codable, Equatable {
        let draftID: UUID
        let revision: UUID
    }
    struct NoteDisposition: Codable, Equatable {
        let revision: UUID
        // A nil ID records an acknowledged, unresolved attempt, not a success.
        let favoriteID: UInt32?
        let acknowledgedID: UInt32?
        var valid: Bool { favoriteID != 0 && acknowledgedID != 0 && (favoriteID == nil || acknowledgedID == nil) }
    }
    struct ChatVisualDisposition: Codable, Equatable {
        let favoriteID: UInt32?
        let acknowledgedID: UInt32?
        var valid: Bool { favoriteID != 0 && acknowledgedID != 0 && (favoriteID == nil || acknowledgedID == nil) }
    }
    struct Review: Codable, Equatable {
        let operation: UUID
        let kind: String
        let target: UInt32?
        var note: NoteSubject? = nil
        var acknowledgedID: UInt32? = nil
        var expectedSequence: UInt32? = nil
        var deleteTargets: [CloudFavoriteDeleteBatch.Target]? = nil
        var tagTargets: [CloudFavoriteTagBatch.Target]? = nil
        var chatVisualSourceID: UInt64? = nil
        var expectedDeleteSequence: UInt32? = nil
        var deleteAcknowledged: Bool? = nil
        var verifiesBatchDeletion: Bool? = nil
        var batchDeleteAcknowledgedIDs: [UInt32]? = nil
        var isInlineSave: Bool { kind == "save_text" || kind == "save_link" || kind == "save_chat_visual" }
        var acknowledgedSaveID: UInt32? {
            guard valid, note != nil || isInlineSave, let acknowledgedID, acknowledgedID > 0 else { return nil }
            return acknowledgedID
        }
        var singleDeleteTarget: CloudFavoriteDeleteBatch.Target? {
            guard kind == "delete", valid, let target, let expectedDeleteSequence else { return nil }
            return .init(id: target, sequence: expectedDeleteSequence)
        }
        var batchDeleteSyncTargets: [CloudFavoriteDeleteBatch.Target]? {
            guard verifiesBatchDeletion == true, valid, let deleteTargets else { return nil }
            guard let batchDeleteAcknowledgedIDs else { return deleteTargets }
            return deleteTargets.filter { batchDeleteAcknowledgedIDs.contains($0.id) }
        }
        var valid: Bool {
            guard kind == "delete_batch" || (verifiesBatchDeletion == nil && batchDeleteAcknowledgedIDs == nil) else { return false }
            if kind == "delete" {
                return (target ?? 0) > 0 && note == nil && acknowledgedID == nil &&
                    expectedSequence == nil && deleteTargets == nil && tagTargets == nil && chatVisualSourceID == nil &&
                    expectedDeleteSequence != 0 &&
                    (deleteAcknowledged == nil || (deleteAcknowledged == true && expectedDeleteSequence != nil))
            }
            guard expectedDeleteSequence == nil, deleteAcknowledged == nil else { return false }
            if kind == "save_chat_visual" {
                return (chatVisualSourceID ?? 0) > 0 && target == nil && note == nil && acknowledgedID != 0 &&
                    expectedSequence == nil && deleteTargets == nil && tagTargets == nil
            }
            guard chatVisualSourceID == nil else { return false }
            if kind == "delete_batch" {
                guard target == nil, note == nil, acknowledgedID == nil, expectedSequence == nil, tagTargets == nil,
                      verifiesBatchDeletion != false, let deleteTargets, CloudFavoriteDeleteBatch.valid(deleteTargets)
                else { return false }
                guard let batchDeleteAcknowledgedIDs else { return true }
                return verifiesBatchDeletion == true && !batchDeleteAcknowledgedIDs.isEmpty &&
                    batchDeleteAcknowledgedIDs.count <= deleteTargets.count &&
                    zip(batchDeleteAcknowledgedIDs, batchDeleteAcknowledgedIDs.dropFirst()).allSatisfy { $0.0 < $0.1 } &&
                    Set(batchDeleteAcknowledgedIDs).isSubset(of: Set(deleteTargets.map(\.id)))
            }
            if kind == "add_tags_batch" {
                return target == nil && note == nil && acknowledgedID == nil && expectedSequence == nil && deleteTargets == nil &&
                    tagTargets.map(CloudFavoriteDeleteBatch.valid) == true
            }
            guard deleteTargets == nil, tagTargets == nil else { return false }
            if ["edit_note", "edit_note_assets", "edit_note_todos", "edit_note_links", "edit_note_link_structure",
                "edit_note_paragraphs", "edit_note_blocks"].contains(kind) {
                return (target ?? 0) > 0 && (expectedSequence ?? 0) > 0 && note == nil && acknowledgedID == nil
            }
            guard expectedSequence == nil else { return false }
            return switch kind {
            case "save_note", "save_mixed_note": target == nil && note != nil && acknowledgedID != 0
            case "save_text", "save_link": target == nil && note == nil && acknowledgedID != 0
            case "edit_text", "edit_link", "tags":
                note == nil && acknowledgedID == nil && (target.map { $0 > 0 } ?? false)
            default: false
            }
        }
    }
    struct Snapshot: Codable, Equatable {
        var format = 1
        let account: String
        var key = ""
        var more = false
        var updated: Date?
        // Optional for caches written before durable cycle detection. The
        // live cursor remains the existing key; the active chain stores
        // fingerprints only and is cleared on a verified end-of-list page.
        var continuationDigests: [String]?
        var pending: Review?
        // Optional for compatibility with existing snapshots. Do not evict a
        // disposition when deleting a local draft or seeing a cloud tombstone.
        var noteDispositions: [UUID: NoteDisposition]?
        // Per-account source server IDs only. No chat packet, peer, or media.
        var chatVisualDispositions: [UInt64: ChatVisualDisposition]?
        // A confirmed or manually reviewed edit consumes that item version. Do
        // not evict on sync/tombstones; a newer live sequence remains eligible.
        var noteEditWatermarks: [UInt32: UInt32]?
        // A confirmed deletion or explicitly reviewed unknown batch consumes
        // these exact cached versions, but does not alter any synced record.
        var batchDeleteWatermarks: [UInt32: UInt32]?
        // Separate from delete/edit: an acknowledged tag write should not
        // block other deliberate write kinds, or tags on a newer version.
        var batchTagWatermarks: [UInt32: UInt32]?
        // Tombstones retain sequence ordering but are never shown.
        var records: [UInt32: CloudFavorite] = [:]

        func noteStatus(_ draftID: UUID) -> NoteStatus {
            if pending?.note?.draftID == draftID { return .pending }
            guard let disposition = noteDispositions?[draftID] else { return .available }
            return disposition.favoriteID == nil ? .unresolved : .confirmed
        }

        func chatVisualStatus(_ messageID: UInt64) -> NoteStatus {
            if pending?.chatVisualSourceID == messageID { return .pending }
            guard let disposition = chatVisualDispositions?[messageID] else { return .available }
            return disposition.favoriteID == nil ? .unresolved : .confirmed
        }

        func canEditNote(id: UInt32, sequence: UInt32) -> Bool {
            guard id > 0, sequence > (noteEditWatermarks?[id] ?? 0) else { return false }
            if let record = records[id], record.sequence >= sequence, record.deleted || record.sequence > sequence {
                return false
            }
            return pending?.target != id || pending?.expectedSequence == nil
        }

        func canBatchDelete(_ target: CloudFavoriteDeleteBatch.Target) -> Bool {
            target.sequence < UInt32.max && canBatchChange(target, watermarks: batchDeleteWatermarks)
        }

        func confirmedBatchDeletionIDs(_ targets: [CloudFavoriteDeleteBatch.Target]) -> Set<UInt32> {
            Set(targets.compactMap { target in
                guard target.id > 0, target.sequence > 0, let row = records[target.id], row.id == target.id,
                      row.deleted, row.syncDeletion == true, row.sequence > target.sequence else { return nil }
                return target.id
            })
        }

        func canBatchTag(_ target: CloudFavoriteTagBatch.Target) -> Bool {
            canBatchChange(target, watermarks: batchTagWatermarks)
        }

        private func canBatchChange(_ target: CloudFavoriteDeleteBatch.Target, watermarks: [UInt32: UInt32]?) -> Bool {
            guard target.id > 0, target.sequence > (watermarks?[target.id] ?? 0),
                  let item = records[target.id], !item.deleted, item.sequence == target.sequence
            else { return false }
            return true
        }

        var missingTagIndexCount: Int {
            records.values.lazy.filter { !$0.deleted && $0.sequence > 0 && $0.tagIndexed != true }.count
        }

        var missingMetadataIndexCount: Int {
            records.values.lazy.filter { Self.indexIncomplete($0, includeCreation: true, includeNoteSearch: true) }.count
        }

        /// A successfully checked empty label list is known. Rows with no
        /// trustworthy labels, including ID-only or unversioned records,
        /// still make a search by label incomplete.
        func unknownTagCount(for type: Int32?) -> Int {
            records.values.lazy.filter { !$0.deleted && (type == nil || $0.type == type) && $0.tags == nil }.count
        }

        func tagIndexTargets(excluding deferred: Set<CloudFavoriteTagIndex.Target>,
                             only ids: Set<UInt32>? = nil, includeCreation: Bool = false,
                             includeNoteSearch: Bool = false) -> [CloudFavoriteTagIndex.Target] {
            Array(indexTargets(only: ids, excluding: deferred, includeCreation: includeCreation,
                               includeNoteSearch: includeNoteSearch).prefix(CloudFavoriteTagIndex.batchLimit))
        }

        /// Freeze a deterministic inventory of the current scoped versions.
        /// The caller retains the wire batch size and rechecks before each read.
        func metadataIndexTargets(only ids: Set<UInt32>? = nil) -> [CloudFavoriteTagIndex.Target] {
            Array(indexTargets(only: ids, excluding: [], includeCreation: true,
                               includeNoteSearch: true).prefix(CloudFavoritesCache.capacity))
        }

        func needsMetadataIndex(_ target: CloudFavoriteTagIndex.Target) -> Bool {
            guard let row = records[target.id], row.id == target.id, row.sequence == target.sequence else { return false }
            return Self.indexIncomplete(row, includeCreation: true, includeNoteSearch: true)
        }

        private static func indexIncomplete(_ item: CloudFavorite, includeCreation: Bool,
                                            includeNoteSearch: Bool) -> Bool {
            item.id > 0 && !item.deleted && item.sequence > 0 &&
                (item.tagIndexed != true || (includeCreation && item.creationIndexed != true) ||
                 (includeNoteSearch && item.type == 18 && item.noteSearch == nil))
        }

        private func indexTargets(only ids: Set<UInt32>?, excluding deferred: Set<CloudFavoriteTagIndex.Target>,
                                  includeCreation: Bool, includeNoteSearch: Bool) -> [CloudFavoriteTagIndex.Target] {
            records.values.lazy
                .filter { (ids?.contains($0.id) ?? true) &&
                    Self.indexIncomplete($0, includeCreation: includeCreation, includeNoteSearch: includeNoteSearch) }
                .map { CloudFavoriteTagIndex.Target(id: $0.id, sequence: $0.sequence) }
                .filter { !deferred.contains($0) }
                .sorted { $0.id < $1.id }
        }

        var favorites: [CloudFavorite] {
            records.values.filter { !$0.deleted }.sorted {
                $0.updated == $1.updated ? $0.id > $1.id : $0.updated > $1.updated
            }
        }
    }
    private nonisolated static let capacity = 12_000
    private static let continuationCapacity = capacity + 1
    private static let noteCapacity = 512
    private static let baseMaxBytes = 12 * 1024 * 1024
    private static let maxBytes = baseMaxBytes + capacity * CloudFavoriteNoteSearchProjection.maxCacheBytes
    let account: String
    var directory: URL? = nil

    func load() throws -> Snapshot {
        let path = try path()
        let data: Data
        do {
            guard let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= Self.maxBytes else { throw Issue.damaged }
            data = try Data(contentsOf: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Snapshot(account: account)
        }
        guard data.count <= Self.maxBytes else { throw Issue.damaged }
        let saved = try JSONDecoder().decode(Snapshot.self, from: data)
        guard saved.format == 1, saved.account == account, Self.validKey(saved.key),
              (!saved.more || !saved.key.isEmpty), saved.records.count <= Self.capacity,
              Self.cacheSizeAllowed(data.count, snapshot: saved),
              Self.validContinuation(saved),
              saved.updated?.timeIntervalSince1970.isFinite != false,
              saved.pending?.valid != false,
              (saved.chatVisualDispositions?.count ?? 0) <= Self.capacity,
              saved.chatVisualDispositions?.allSatisfy({ $0.key > 0 && $0.value.valid }) != false,
              saved.pending?.chatVisualSourceID.map({ saved.chatVisualDispositions?[$0] == nil &&
                  (saved.chatVisualDispositions?.count ?? 0) < Self.capacity }) != false,
              (saved.noteEditWatermarks?.count ?? 0) <= Self.capacity,
              saved.noteEditWatermarks?.allSatisfy({ $0.key > 0 && $0.value > 0 }) != false,
              (saved.batchDeleteWatermarks?.count ?? 0) <= Self.capacity,
              saved.batchDeleteWatermarks?.allSatisfy({ $0.key > 0 && $0.value > 0 }) != false,
              saved.pending?.deleteTargets?.allSatisfy({ target in
                  target.sequence > (saved.batchDeleteWatermarks?[target.id] ?? 0)
              }) != false,
              (saved.batchTagWatermarks?.count ?? 0) <= Self.capacity,
              saved.batchTagWatermarks?.allSatisfy({ $0.key > 0 && $0.value > 0 }) != false,
              saved.pending?.tagTargets?.allSatisfy({ target in
                  target.sequence > (saved.batchTagWatermarks?[target.id] ?? 0)
              }) != false,
              saved.pending?.expectedSequence.map({ sequence in
                  guard let id = saved.pending?.target else { return false }
                  return (saved.noteEditWatermarks?[id] ?? 0) < sequence &&
                      (saved.noteEditWatermarks?[id] != nil || (saved.noteEditWatermarks?.count ?? 0) < Self.capacity)
              }) != false,
              (saved.noteDispositions?.count ?? 0) <= Self.noteCapacity,
              saved.noteDispositions?.values.allSatisfy(\.valid) != false,
              saved.pending?.note.map({ saved.noteDispositions?[$0.draftID] == nil &&
                  (saved.noteDispositions?.count ?? 0) < Self.noteCapacity }) != false,
              saved.records.allSatisfy({ $0.key == $0.value.id && $0.value.valid }) else { throw Issue.damaged }
        return saved
    }

    func apply(_ page: CloudFavoritesPage, against before: Snapshot) throws -> Snapshot {
        guard before.account == account, try load() == before else { throw Issue.changed }
        guard Self.validKey(page.key), page.changes.count <= 1024,
              page.changes.allSatisfy(\.valid),
              Set(page.changes.map(\.id)).count == page.changes.count,
              !page.more && page.changes.isEmpty || (!page.key.isEmpty && page.key != before.key),
              before.key.isEmpty || !page.key.isEmpty else { throw Issue.invalidPage }
        var next = before
        let trail = before.continuationDigests ?? [Self.cursorDigest(before.key)]
        let candidate = Self.cursorDigest(page.key)
        if page.key != before.key, trail.contains(candidate) {
            throw Issue.cursorLoop
        }
        if page.more {
            guard trail.count < Self.continuationCapacity else { throw Issue.continuationLimit }
            next.continuationDigests = trail + [candidate]
        } else {
            next.continuationDigests = nil
        }
        for incoming in page.changes {
            if let prior = next.records[incoming.id] {
                if prior.sequence > incoming.sequence { continue }
                if prior.sequence == incoming.sequence {
                    // An explicit tombstone wins a same-sequence late hydration.
                    if prior.deleted && !incoming.deleted { continue }
                    // Detail hydration may have recorded this version with
                    // a different type or timestamp. The explicit sync
                    // event is authoritative over that unproved tombstone.
                    if prior.deleted && incoming.deleted && incoming.syncDeletion == true && prior.syncDeletion != true {
                        next.records[incoming.id] = incoming
                        continue
                    }
                    if prior.deleted == incoming.deleted {
                        guard let merged = prior.mergingTagProjection(from: incoming) else { throw Issue.invalidPage }
                        next.records[incoming.id] = merged
                        continue
                    }
                }
            }
            next.records[incoming.id] = incoming
        }
        // Only an explicit tombstone from this page, merged at its own
        // newer sequence rather than ignored as stale, proves the goal.
        // This does not attribute the deletion to the submitted request.
        func hasIncomingDeletionProof(for target: CloudFavoriteDeleteBatch.Target) -> Bool {
            guard let incoming = page.changes.first(where: {
               $0.id == target.id && $0.deleted && $0.syncDeletion == true && $0.sequence > target.sequence
            }), let merged = next.records[target.id] else { return false }
            return merged.deleted && merged.syncDeletion == true && merged.sequence == incoming.sequence
        }
        if let target = before.pending?.singleDeleteTarget, hasIncomingDeletionProof(for: target) {
            next.pending = nil
        } else if let targets = before.pending?.batchDeleteSyncTargets,
                  targets.contains(where: hasIncomingDeletionProof(for:)),
                  next.confirmedBatchDeletionIDs(targets).count == targets.count {
            next.batchDeleteWatermarks = try Self.consuming(targets, from: next.batchDeleteWatermarks)
            next.pending = nil
        }
        guard next.records.count <= Self.capacity else { throw Issue.full }
        next.key = page.key
        next.more = page.more
        next.updated = .now
        try persist(next)
        return next
    }

    private static func cursorDigest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validContinuation(_ snapshot: Snapshot) -> Bool {
        guard let trail = snapshot.continuationDigests else { return true }
        return snapshot.more && (2...continuationCapacity).contains(trail.count) &&
            trail.last == cursorDigest(snapshot.key) &&
            trail.allSatisfy(CloudFavoriteNoteBody.validRevision) &&
            Set(trail).count == trail.count
    }

    func applyTagIndex(_ page: CloudFavoriteTagIndex, targets: [CloudFavoriteTagIndex.Target],
                       against before: Snapshot) throws -> Snapshot {
        guard before.account == account, try load() == before else { throw Issue.changed }
        guard page.matches(targets) else { throw Issue.invalidPage }
        var next = before
        for entry in page.entries {
            guard var item = next.records[entry.id], !item.deleted, item.sequence == entry.sequence
            else { throw Issue.changed }
            guard entry.inspected else { continue }
            if item.tagIndexed == true {
                // An older reread never erases or contradicts known tags.
                if let known = item.tags, let refreshed = entry.tags, known != refreshed { throw Issue.invalidPage }
            }
            item.tagIndexed = true
            item.tags = item.tags ?? entry.tags
            guard item.mergeDateProjection(inspected: entry.creationIndexed, createdAt: entry.createdAt,
                                           fallback: entry.dateFallsBackToUpdate),
                  item.mergeNoteSearchProjection(entry.noteSearch),
                  item.valid else { throw Issue.invalidPage }
            next.records[entry.id] = item
        }
        if next != before { try persist(next) }
        return next
    }

    func begin(_ command: CloudFavoriteCommand) throws -> Review {
        var next = try load()
        guard next.pending == nil else { throw Issue.pendingWrite }
        guard command.scopedAccount.map({ $0 == account }) ?? true else { throw Issue.changed }
        var subject: NoteSubject?
        if let note = command.note {
            guard next.noteStatus(note.draftID) == .available else { throw Issue.noteAlreadyHandled }
            guard (next.noteDispositions?.count ?? 0) < Self.noteCapacity else { throw Issue.full }
            subject = .init(draftID: note.draftID, revision: note.revision)
        }
        if let asset = command.chatVisual {
            guard next.chatVisualStatus(asset.messageID) == .available else { throw Issue.chatVisualAlreadyHandled }
            guard (next.chatVisualDispositions?.count ?? 0) < Self.capacity else { throw Issue.full }
        }
        if let edit = command.noteEdit {
            guard next.canEditNote(id: edit.id, sequence: edit.sequence) else { throw Issue.noteEditAlreadyHandled }
            guard next.noteEditWatermarks?[edit.id] != nil || (next.noteEditWatermarks?.count ?? 0) < Self.capacity
            else { throw Issue.full }
        }
        if let batch = command.batchDelete {
            guard batch.targets.allSatisfy({ $0.sequence < UInt32.max }) else { throw Issue.invalidPage }
            guard batch.targets.allSatisfy(next.canBatchDelete) else { throw Issue.changed }
            let marks = next.batchDeleteWatermarks ?? [:]
            let additions = batch.targets.lazy.filter { marks[$0.id] == nil }.count
            guard marks.count + additions <= Self.capacity else { throw Issue.full }
        }
        if let batch = command.batchTags {
            guard batch.targets.allSatisfy(next.canBatchTag) else { throw Issue.changed }
            let marks = next.batchTagWatermarks ?? [:]
            let additions = batch.targets.lazy.filter { marks[$0.id] == nil }.count
            guard marks.count + additions <= Self.capacity else { throw Issue.full }
        }
        let deleteSequence: UInt32?
        if case .delete(let id, let sequence) = command {
            // No UInt32 sequence can prove a newer deletion for this review.
            guard sequence < UInt32.max else { throw Issue.invalidPage }
            if let consumed = next.batchDeleteWatermarks?[id], sequence <= consumed { throw Issue.changed }
            deleteSequence = sequence
        }
        else { deleteSequence = nil }
        let review = Review(operation: UUID(), kind: command.kind, target: command.expectedID, note: subject,
                            expectedSequence: command.noteEdit?.sequence, deleteTargets: command.batchDelete?.targets,
                            tagTargets: command.batchTags?.targets, chatVisualSourceID: command.chatVisual?.messageID,
                            expectedDeleteSequence: deleteSequence,
                            verifiesBatchDeletion: command.batchDelete == nil ? nil : true)
        guard review.valid else { throw Issue.invalidPage }
        next.pending = review
        try persist(next)
        return review
    }

    func finish(_ review: Review) throws {
        guard review.note == nil, review.expectedSequence == nil, review.deleteTargets == nil,
              review.tagTargets == nil, review.chatVisualSourceID == nil, review.expectedDeleteSequence == nil
        else { throw Issue.changed }
        try resolve(review, disposition: nil)
    }

    func finish(_ review: Review, receipt: CloudFavoriteReceipt) throws {
        if let targets = review.tagTargets {
            guard review.valid, receipt.id == nil, receipt.deleteResults == nil else { throw Issue.invalidPage }
            switch receipt.outcome {
            case .needsReview:
                guard CloudFavoriteTagBatch.validUncertainty(receipt, targets: targets) else { throw Issue.invalidPage }
                throw Issue.changed
            case .rejected, .notSubmitted:
                guard receipt.tagResults == nil else { throw Issue.invalidPage }
                try resolve(review, disposition: nil)
            case .accepted:
                guard let results = receipt.tagResults, CloudFavoriteTagBatch.matches(results, targets: targets),
                      !results.contains(where: { $0.status == .needsReview }) else { throw Issue.invalidPage }
                let confirmed = Set(results.lazy.filter { $0.status == .confirmed }.map(\.id))
                try resolve(review, disposition: nil, consumedTags: targets.filter { confirmed.contains($0.id) })
            }
            return
        }
        guard receipt.tagResults == nil else { throw Issue.invalidPage }
        if let targets = review.deleteTargets {
            guard review.valid, receipt.id == nil else { throw Issue.invalidPage }
            switch receipt.outcome {
            case .needsReview:
                throw Issue.changed
            case .rejected, .notSubmitted:
                guard receipt.deleteResults == nil, review.batchDeleteAcknowledgedIDs == nil else { throw Issue.invalidPage }
                try resolve(review, disposition: nil)
            case .accepted:
                if review.verifiesBatchDeletion == true {
                    guard let results = receipt.orderedBatchDeletionResults(for: targets),
                          review.batchDeleteAcknowledgedIDs == nil else { throw Issue.invalidPage }
                    guard !results.contains(where: \.deleted) else { throw Issue.changed }
                    try resolve(review, disposition: nil)
                    return
                }
                guard let results = receipt.deleteResults,
                      CloudFavoriteDeleteBatch.matches(results, targets: targets)
                else { throw Issue.invalidPage }
                let deleted = Set(results.lazy.filter(\.deleted).map(\.id))
                try resolve(review, disposition: nil, consumedDeletes: targets.filter { deleted.contains($0.id) })
            }
            return
        }
        guard receipt.deleteResults == nil else { throw Issue.invalidPage }
        switch receipt.outcome {
        case .needsReview:
            throw Issue.changed
        case .rejected, .notSubmitted:
            guard receipt.id == nil, review.acknowledgedID == nil, review.deleteAcknowledged != true
            else { throw Issue.invalidPage }
            try resolve(review, disposition: nil)
        case .accepted:
            guard let id = receipt.id, id > 0,
                  review.target.map({ $0 == id }) ?? true,
                  review.acknowledgedID.map({ $0 == id }) ?? true else { throw Issue.invalidPage }
            guard review.singleDeleteTarget == nil else { throw Issue.changed }
            try resolve(review, disposition: review.note.map {
                .init(revision: $0.revision, favoriteID: id, acknowledgedID: nil)
            }, consumeNoteEdit: review.expectedSequence != nil,
                chatVisual: review.chatVisualSourceID.map { _ in .init(favoriteID: id, acknowledgedID: nil) })
        }
    }

    func recordBatchDeleteAcknowledgement(_ review: Review, receipt: CloudFavoriteReceipt) throws {
        guard review.valid, review.verifiesBatchDeletion == true, let targets = review.deleteTargets,
              let results = receipt.orderedBatchDeletionResults(for: targets) else { throw Issue.invalidPage }
        let accepted = results.filter(\.deleted).map(\.id)
        guard !accepted.isEmpty else { throw Issue.invalidPage }
        var next = try load()
        guard next.pending == review else { throw Issue.changed }
        if let existing = review.batchDeleteAcknowledgedIDs {
            guard existing == accepted else { throw Issue.invalidPage }
            return
        }
        next.pending?.batchDeleteAcknowledgedIDs = accepted
        try persist(next)
        guard try load().pending == next.pending else { throw Issue.changed }
    }

    func recordSingleDeleteAcknowledgement(_ review: Review, receipt: CloudFavoriteReceipt) throws {
        guard let target = review.singleDeleteTarget, receipt.acknowledgesSingleDeletion(of: target.id)
        else { throw Issue.invalidPage }
        var next = try load()
        guard next.pending == review else { throw Issue.changed }
        if review.deleteAcknowledged == true { return }
        next.pending?.deleteAcknowledged = true
        try persist(next)
        guard try load().pending == next.pending else { throw Issue.changed }
    }

    func retainAcknowledgedSaveID(_ review: Review, id: UInt32) throws {
        guard (review.note != nil || review.isInlineSave), id > 0,
              review.acknowledgedID.map({ $0 == id }) ?? true else {
            throw Issue.invalidPage
        }
        var next = try load()
        guard next.pending == review else { throw Issue.changed }
        next.pending?.acknowledgedID = id
        try persist(next)
    }

    func recordInlineSaveAcknowledgement(_ review: Review, receipt: CloudFavoriteReceipt) throws -> UInt32? {
        guard review.valid, let id = receipt.retainableInlineSaveAcknowledgement(for: review.kind) else { return nil }
        if let priorID = review.acknowledgedID {
            guard priorID == id else { throw Issue.invalidPage }
        } else {
            try retainAcknowledgedSaveID(review, id: id)
        }
        var expected = review
        expected.acknowledgedID = id
        guard try load().pending == expected else { throw Issue.changed }
        return id
    }

    func acknowledgeUncertainty(_ review: Review) throws {
        try resolve(review, disposition: review.note.map {
            .init(revision: $0.revision, favoriteID: nil, acknowledgedID: review.acknowledgedID)
        }, consumeNoteEdit: review.expectedSequence != nil,
                    consumedDeletes: review.batchDeleteSyncTargets ?? review.deleteTargets ?? [],
                    consumedTags: review.tagTargets ?? [],
                    chatVisual: review.chatVisualSourceID.map { _ in .init(favoriteID: nil, acknowledgedID: review.acknowledgedID) })
    }

    private func resolve(_ review: Review, disposition: NoteDisposition?, consumeNoteEdit: Bool = false,
                         consumedDeletes: [CloudFavoriteDeleteBatch.Target] = [],
                         consumedTags: [CloudFavoriteTagBatch.Target] = [],
                         chatVisual: ChatVisualDisposition? = nil) throws {
        var next = try load()
        guard next.pending == review else { throw Issue.changed }
        if let disposition, let draftID = review.note?.draftID {
            var notes = next.noteDispositions ?? [:]
            guard notes[draftID] == nil, notes.count < Self.noteCapacity else { throw Issue.changed }
            notes[draftID] = disposition
            next.noteDispositions = notes
        }
        if let chatVisual, let messageID = review.chatVisualSourceID {
            var dispositions = next.chatVisualDispositions ?? [:]
            guard chatVisual.valid, dispositions[messageID] == nil, dispositions.count < Self.capacity else { throw Issue.changed }
            dispositions[messageID] = chatVisual
            next.chatVisualDispositions = dispositions
        }
        if consumeNoteEdit {
            guard let id = review.target, let sequence = review.expectedSequence else { throw Issue.changed }
            var edits = next.noteEditWatermarks ?? [:]
            guard sequence > (edits[id] ?? 0), edits[id] != nil || edits.count < Self.capacity
            else { throw Issue.changed }
            edits[id] = sequence
            next.noteEditWatermarks = edits
        }
        if !consumedDeletes.isEmpty {
            next.batchDeleteWatermarks = try Self.consuming(consumedDeletes, from: next.batchDeleteWatermarks)
        }
        if !consumedTags.isEmpty {
            next.batchTagWatermarks = try Self.consuming(consumedTags, from: next.batchTagWatermarks)
        }
        next.pending = nil
        try persist(next)
    }

    private static func consuming(_ targets: [CloudFavoriteDeleteBatch.Target], from watermarks: [UInt32: UInt32]?) throws -> [UInt32: UInt32] {
        var marks = watermarks ?? [:]
        for target in targets {
            guard target.sequence > (marks[target.id] ?? 0),
                  marks[target.id] != nil || marks.count < Self.capacity else { throw Issue.changed }
            marks[target.id] = target.sequence
        }
        return marks
    }

    static func cacheSizeAllowed(_ bytes: Int, snapshot: Snapshot, encoder: JSONEncoder? = nil) -> Bool {
        guard bytes > 0, bytes <= maxBytes else { return false }
        var excess = bytes - baseMaxBytes
        if excess <= 0 { return true }
        let encoder = encoder ?? JSONEncoder()
        // Exempt only the added projection field itself. Extra title/tag/
        // other data cannot borrow unused capacity from a short projection.
        for record in snapshot.records.values {
            guard let projection = record.noteSearch else { continue }
            guard let encoded = try? encoder.encode(projection) else { return false }
            excess -= CloudFavoriteNoteSearchProjection.cacheFieldBytes + encoded.count
            if excess <= 0 { return true }
        }
        return false
    }

    private func persist(_ snapshot: Snapshot) throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(snapshot)
        guard Self.cacheSizeAllowed(data.count, snapshot: snapshot, encoder: encoder) else { throw Issue.full }
        let destination = try path()
        #if os(iOS)
        try data.write(to: destination, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: destination, options: .atomic)
        #endif
    }

    static func validKey(_ key: String) -> Bool {
        guard key.utf8.count <= 10_924, let bytes = Data(base64Encoded: key),
              bytes.count <= 8192 else { return false }
        return bytes.base64EncodedString() == key
    }

    private func path() throws -> URL {
        guard FavoriteContent.validIdentifier(account) else { throw Issue.damaged }
        let folder: URL
        if let directory {
            folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } else {
            let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let root = base.appendingPathComponent("CloudFavorites-v1", isDirectory: true)
            #if os(iOS)
            var protected = root
            try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700,
                                                                  .protectionKey: FileProtectionType.complete])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try protected.setResourceValues(values)
            folder = protected
            #else
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            folder = root
            #endif
        }
        let token = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("cloud-" + token + ".json")
    }
}
