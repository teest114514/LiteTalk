import Foundation
import CryptoKit
import Darwin

struct ContactAvatarKey: Hashable {
    let peer: String
    let room: String?
}

struct ContactAvatarRequest: Hashable {
    let key: ContactAvatarKey
    let epoch: UUID
}

struct ContactAvatarReply: Decodable {
    let peer: String
    let room: String?
    let pixels: Data

    func matches(_ key: ContactAvatarKey) -> Bool {
        peer == key.peer && room == key.room && !pixels.isEmpty && pixels.count <= 128 * 1024
    }
}

typealias ContactAvatarCache<Value> = ForegroundImageCache<ContactAvatarKey, Value>

enum ContactAvatarMemoryPolicy {
    static let entries = 384
    static let bytes = 48 * 1024 * 1024

    static func cost(width: Int, height: Int, bytesPerRow: Int) -> Int? {
        guard (1...256).contains(width), (1...256).contains(height), bytesPerRow > 0 else { return nil }
        let (cost, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        return !overflow && cost <= bytes ? cost : nil
    }
}

struct ForegroundImageCache<Key: Hashable, Value> {
    struct Entry {
        let value: Value?
        let expires: ContinuousClock.Instant
        fileprivate let cost: Int
    }

    private let limit: Int
    private let byteLimit: Int
    private var bytes = 0
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    init(limit: Int = 48, byteLimit: Int = .max) {
        self.limit = max(1, limit)
        self.byteLimit = max(0, byteLimit)
    }

    private mutating func discard(_ key: Key) {
        if let entry = entries.removeValue(forKey: key) { bytes -= entry.cost }
    }

    mutating func get(_ key: Key, at now: ContinuousClock.Instant) -> Entry? {
        order.removeAll { $0 == key }
        guard let entry = entries[key], entry.expires > now else {
            discard(key)
            return nil
        }
        order.append(key)
        return entry
    }

    mutating func put(_ value: Value?, for key: Key, at now: ContinuousClock.Instant,
                      lifetime: Duration? = nil, cost: Int = 0) {
        order.removeAll { $0 == key }
        discard(key)
        let cost = value == nil ? 0 : cost
        guard (0...byteLimit).contains(cost) else { return }
        while !order.isEmpty && (order.count >= limit || bytes > byteLimit - cost) {
            discard(order.removeFirst())
        }
        order.append(key)
        entries[key] = .init(value: value, expires: now + (lifetime ?? .seconds(value == nil ? 90 : 900)), cost: cost)
        bytes += cost
    }

    mutating func invalidate(_ matches: (Key) -> Bool) {
        for key in order.filter(matches) { discard(key) }
        order.removeAll(where: matches)
    }
}

/// A bounded, purgeable cache for verified contact thumbnails. Room-member
/// images keep their separate, foreground-only membership scope.
struct ContactAvatarDiskCache {
    static let maximumBytes = 128 * 1024
    static let refreshInterval: TimeInterval = 60 * 60
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    static let temporaryRetryInterval: Duration = .seconds(10)
    static let retryInterval: Duration = .seconds(15 * 60)
    let directory: URL
    var limit = 512

    static func accountDirectory(_ account: String, beneath root: URL) -> URL {
        root.appendingPathComponent(digest(["avatar-v1", account]), isDirectory: true)
    }

    private static func digest(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func file(for key: ContactAvatarKey) -> URL? {
        guard key.room == nil else { return nil }
        return directory.appendingPathComponent(Self.digest(["contact", key.peer]) + ".thumb")
    }

    private static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    }

    private static func marker(for file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("used")
    }

    private static func matchesCacheName(_ url: URL, ext: String) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent.utf8
        return url.pathExtension == ext && stem.count == 64 &&
            stem.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Call after a thumbnail has been decoded successfully. A zero-byte
    /// marker is replaceable metadata, never an image or its freshness stamp.
    func recordUse(_ key: ContactAvatarKey) {
        guard let file = file(for: key) else { return }
        let parent = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard parent >= 0 else { return }
        defer { Darwin.close(parent) }
        let source = Darwin.openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else { return }
        defer { Darwin.close(source) }
        var thumb = stat()
        guard fstat(source, &thumb) == 0, (thumb.st_mode & S_IFMT) == S_IFREG, thumb.st_nlink == 1,
              (1...Self.maximumBytes).contains(Int(thumb.st_size)) else { return }
        let age = Date.now.timeIntervalSince(Self.date(thumb.st_mtimespec))
        guard age >= -60, age < Self.maximumAge else { return }

        let marker = Darwin.openat(parent, Self.marker(for: file).lastPathComponent,
            O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard marker >= 0 else { return }
        defer { Darwin.close(marker) }
        var info = stat()
        guard fstat(marker, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, info.st_size == 0 else { return }
        _ = Darwin.futimens(marker, nil)
    }

    func read(_ key: ContactAvatarKey, now: Date = .now) -> (pixels: Data, refreshAfter: TimeInterval)? {
        guard let file = file(for: key) else { return nil }
        let fd = file.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              (1...Self.maximumBytes).contains(Int(info.st_size)) else { return nil }
        let written = Self.date(info.st_mtimespec)
        let age = now.timeIntervalSince(written)
        guard age >= -60, age < Self.maximumAge, let bytes = try? handle.read(upToCount: Int(info.st_size) + 1),
              bytes.count == Int(info.st_size) else { return nil }
        return (bytes, max(0, Self.refreshInterval - max(0, age)))
    }

    func write(_ pixels: Data, for key: ContactAvatarKey) throws {
        guard let file = file(for: key), (1...Self.maximumBytes).contains(pixels.count) else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try pixels.write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try pixels.write(to: file, options: .atomic)
        #endif
        try? fm.removeItem(at: Self.marker(for: file))
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let now = Date.now
        var usage: [String: Date] = [:]
        func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
        for url in files where Self.matchesCacheName(url, ext: "used") {
            guard let attrs = try? url.resourceValues(forKeys: keys),
                  attrs.isRegularFile == true, attrs.isSymbolicLink == false, attrs.fileSize == 0,
                  let date = attrs.contentModificationDate, date <= now else { continue }
            usage[stem(url)] = date
        }
        let cutoff = now.addingTimeInterval(-Self.maximumAge)
        var readable: [(URL, Date)] = []
        for url in files where Self.matchesCacheName(url, ext: "thumb") {
            guard let attrs = try? url.resourceValues(forKeys: keys), attrs.isRegularFile == true,
                  attrs.isSymbolicLink == false, let size = attrs.fileSize, (1...Self.maximumBytes).contains(size),
                  let written = attrs.contentModificationDate, written > cutoff,
                  written <= now.addingTimeInterval(60) else {
                try? fm.removeItem(at: url)
                try? fm.removeItem(at: Self.marker(for: url))
                continue
            }
            let recent = usage[stem(url)].map { max($0, written) } ?? written
            readable.append((url, recent))
        }
        readable.sort {
            $0.1 == $1.1 ? $0.0.lastPathComponent < $1.0.lastPathComponent : $0.1 > $1.1
        }
        let keep = readable.prefix(max(1, limit))
        let retained = Set(keep.map { stem($0.0) })
        for (url, _) in readable.dropFirst(keep.count) {
            try? fm.removeItem(at: url)
        }
        for url in files where Self.matchesCacheName(url, ext: "used") && !retained.contains(stem(url)) {
            try? fm.removeItem(at: url)
        }
    }

    func invalidate(_ key: ContactAvatarKey) {
        if let file = file(for: key) {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: Self.marker(for: file))
        }
    }
}

struct DirectoryCursor: Codable, Hashable {
    var contacts: UInt32 = 0
    var rooms: UInt32 = 0
}

struct DirectoryPage: Decodable {
    let contacts: UInt32
    let rooms: UInt32
    let more: Bool
    let identities: [String]

    var cursor: DirectoryCursor { .init(contacts: contacts, rooms: rooms) }
}

struct ForegroundDirectorySchedule {
    static let reconciliationInterval: TimeInterval = 15 * 60
    private var next: ContinuousClock.Instant?

    func due(at now: ContinuousClock.Instant, cache: DirectoryCache? = nil, date: Date = .now) -> Bool {
        guard next.map({ now >= $0 }) ?? true else { return false }
        guard let cache, !cache.more, let last = cache.lastFullSync else { return true }
        let age = date.timeIntervalSince(last)
        return age < 0 || age >= Self.reconciliationInterval
    }

    mutating func completed(_ status: DirectoryStatus, at now: ContinuousClock.Instant) {
        next = now + .seconds(status == .partial ? 3 : status == .updated ? Self.reconciliationInterval : 30)
    }
}

struct ContactChangeEvent: Codable {
    enum Kind: String, Codable { case lookup, remove, depart }
    let kind: Kind
    let peer: String
}

struct DeferredContactChange: Codable, Hashable {
    let kind: Int32
    let payload: Data
}

/// Receipt namespaces are local to one account database. A marker covers
/// the entire page even when *none* of its commands have a known projector.
enum DirectoryReceipt {
    private static let hex = Array("0123456789abcdef".utf8)
    static func hash(_ bytes: Data) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in SHA256.hash(data: bytes) {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func key(_ value: String) -> String { hash(Data(value.utf8)) }

    static func cursor(_ value: Data) -> String {
        key("contact-cursor:" + value.base64EncodedString())
    }
}

struct SyncDirectoryEvent: Codable {
    let position: Int
    let kind: ContactChangeEvent.Kind
    let peer: String
}

struct ContactChangePage: Codable {
    let cursor: Data
    let more: Bool
    let events: [ContactChangeEvent]
    let deferred: [DeferredContactChange]
    var rosterVersions: [String: UInt32]? = nil
    var announcementVersions: [String: UInt32]? = nil
    var pinUpdates: [String: Bool]? = nil
    var muteUpdates: [String: Bool]? = nil
    var groupSavedUpdates: [String: Bool]? = nil
    var batchDigest: String? = nil
    var eventPositions: [Int]? = nil

    static let maximumCommands = 10_000
    static let maximumBytes = 16 * 1024 * 1024
    static let archiveChunkBytes = 256 * 1024
    static let archiveChunkCount = 256

    func valid(own: String) -> Bool {
        let versions = (rosterVersions ?? [:]).merging(announcementVersions ?? [:], uniquingKeysWith: min)
        let pins = pinUpdates ?? [:]
        let mutes = muteUpdates ?? [:]
        let savedGroups = groupSavedUpdates ?? [:]
        return cursor.count <= 65_536 && (!more || !cursor.isEmpty) &&
            events.count + deferred.count <= Self.maximumCommands &&
            deferred.allSatisfy { $0.payload.count <= Self.archiveChunkBytes } &&
            deferred.reduce(0, { $0 + $1.payload.count }) <= Self.maximumBytes &&
            versions.count <= Self.maximumCommands &&
            versions.allSatisfy { $0.value > 0 && GroupCreationDraft.validRoom($0.key) } &&
            pins.count <= Self.maximumCommands &&
            mutes.count <= Self.maximumCommands &&
            savedGroups.count <= Self.maximumCommands &&
            pins.keys.allSatisfy { ContactChangeCheckpoint.validTarget($0, own: own) } &&
            mutes.keys.allSatisfy { ContactChangeCheckpoint.validTarget($0, own: own) } &&
            savedGroups.keys.allSatisfy { GroupCreationDraft.validRoom($0) } &&
            events.allSatisfy { event in
                ContactChangeCheckpoint.validTarget(event.peer, own: own) &&
                    (event.kind != .remove || ContactRemarkSnapshot.validPeer(event.peer) || ContactRemarkSnapshot.validBusinessPeer(event.peer) || DirectoryCache.validOpenIM(event.peer)) &&
                    (event.kind != .depart || GroupCreationDraft.validRoom(event.peer))
            }
    }

    struct Receipts {
        let batch: String
        let commands: [String]
    }

    // Preserve v6 event identities. Position is the original wire ordinal,
    // not the index after separating unknown commands into the archive.
    func receipts(prior: Data) -> Receipts? {
        let digest: String
        let positions: [Int]
        if let batchDigest, let eventPositions {
            guard AttachedFile.validDigest(batchDigest), eventPositions.count == events.count,
                  eventPositions.allSatisfy({ (0..<(events.count + deferred.count)).contains($0) }),
                  zip(eventPositions, eventPositions.dropFirst()).allSatisfy({ $0.0 < $0.1 })
            else { return nil }
            digest = batchDigest
            positions = eventPositions
        } else {
            // Older projections have no raw packet. Use a canonical encoding,
            // never a peer alone, as the recovery identity.
            guard batchDigest == nil, eventPositions == nil else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            guard let bytes = try? encoder.encode(self) else { return nil }
            // Retrying a removal at its destination cursor changes the input
            // cursor, not the operation. Only a pure, non-authorizing lookup
            // may be reissued from a different checkpoint without a wire ID.
            let recheck = deferred.isEmpty && !events.isEmpty && events.allSatisfy { $0.kind == .lookup }
            let context = recheck ? Data((prior.base64EncodedString() + ":").utf8) : Data()
            digest = DirectoryReceipt.hash(context + bytes)
            positions = Array(events.indices)
        }
        return .init(batch: DirectoryReceipt.key("contact-batch:" + digest),
                     commands: positions.map { DirectoryReceipt.key("contact:\(digest):\($0)") })
    }
}

struct ContactChangeObservation: Decodable {
    let profile: ContactProfile
    let member: Bool?
    let preferences: ThreadPreferences?

    func valid(peer: String, own: String) -> Bool {
        profile.id == peer && ContactChangeCheckpoint.validTarget(peer, own: own) &&
            DirectoryCache.validLabel(profile.displayName) &&
            (member == nil || ContactRemarkSnapshot.validPeer(peer) || ContactRemarkSnapshot.validBusinessPeer(peer) || GroupCreationDraft.validRoom(peer)) &&
            (preferences.map {
                (member == true || GroupCreationDraft.validRoom(peer)) && $0.valid(for: peer, own: own)
            } ?? true)
    }
}

struct ContactChangeCheckpoint: Codable, Equatable {
    var cursor = Data()
    var more = false
    var pending: Set<String> = []
    var deferred: [DeferredContactChange] = []
    // Inline commands are a legacy checkpoint or this transaction's batch.
    var archivedCount: Int?
    var ignoredCount: Int?
    var receipts: [String: String]?
    // Transient only: removed together with the durable staging rows by writeState.
    var completingBatch: String?

    func valid(own: String, staging: Bool = false) -> Bool {
        cursor.count <= 65_536 && (!more || !cursor.isEmpty) && (staging || pending.count <= 10_000) &&
            pending.allSatisfy { Self.validTarget($0, own: own) } &&
            (archivedCount ?? 0) >= (ignoredCount ?? 0) && (ignoredCount ?? 0) >= 0 &&
            (receipts == nil || staging) && (completingBatch == nil || staging) &&
            deferred.count <= (staging ? ContactChangePage.maximumCommands + 256 : 256) &&
            Set(deferred).count == deferred.count &&
            deferred.allSatisfy { $0.payload.count <= ContactChangePage.archiveChunkBytes } &&
            deferred.reduce(0) { $0 + $1.payload.count } <=
                (staging ? ContactChangePage.maximumBytes + ContactChangePage.archiveChunkBytes : ContactChangePage.archiveChunkBytes)
    }

    static func validTarget(_ peer: String, own: String) -> Bool {
        ThreadPreferences.validThread(peer) && peer.lowercased() != own.lowercased()
    }
}

struct ContactLabel: Codable, Equatable, Identifiable, Hashable {
    let id: UInt32
    let name: String
    var isValid: Bool { id != 0 && DirectoryCache.validLabel(name) }
}

/// A directory catalog (empty peer) and a single saved contact have separate
/// proofs. A label assignment replaces the entire set; unknown IDs disable it.
struct DirectoryToolSnapshot: Decodable, Equatable {
    let peer: String
    let version: String
    let labels: [ContactLabel]
    let profile: ContactProfile?
    let assigned: [UInt32]?

    func valid(for target: String, own: String) -> Bool {
        guard target == peer, DirectoryToolChange.validTarget(peer, own: own),
              ContactRemarkSnapshot.validVersion(version), labels.count <= 4096,
              labels.allSatisfy(\.isValid), Set(labels.map(\.id)).count == labels.count else { return false }
        if peer.isEmpty { return profile == nil && assigned == nil }
        guard let profile, profile.id == peer, profile.hasValidNames,
              profile.starred != nil, profile.blocked != nil else { return false }
        if DirectoryCache.validOpenIM(peer) {
            return profile.isWeComContact && assigned == nil && labels.isEmpty
        }
        if let assigned {
            guard assigned.count <= 256, Set(assigned).count == assigned.count,
                  Set(assigned).isSubset(of: Set(labels.map(\.id))),
                  Set(profile.labelIds ?? []) == Set(assigned) else { return false }
        }
        return !profile.isWeComContact && profile.businessKind == nil
    }
}

struct DirectoryToolChange: Codable, Equatable {
    enum Kind: String, Codable {
        case create, rename, delete, assign, star, block
        case wecomRemark = "wecom_remark"
        case wecomRemove = "wecom_remove"
    }
    let kind: Kind
    var name: String? = nil
    var id: UInt32? = nil
    var ids: [UInt32]? = nil
    var enabled: Bool? = nil

    static func validTarget(_ peer: String, own: String) -> Bool {
        !own.isEmpty && peer.caseInsensitiveCompare(own) != .orderedSame &&
            (peer.isEmpty || DirectoryCache.validOpenIM(peer) || ContactRemarkSnapshot.validPeer(peer))
    }

    static func labelName(_ text: String) -> Bool {
        !text.isEmpty && text.utf16.count <= 36 && DirectoryCache.validLabel(text) &&
            text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !text.contains(where: { "、，；,;".contains($0) })
    }

    func valid(for peer: String) -> Bool {
        let hasID = id.map { $0 > 0 && $0 != UInt32.max } == true
        switch kind {
        case .create, .rename:
            return peer.isEmpty && (kind == .create ? id == nil : hasID) &&
                name.map(Self.labelName) == true && enabled == nil && ids == nil
        case .delete:
            return peer.isEmpty && hasID && name == nil && enabled == nil && ids == nil
        case .assign:
            guard !peer.isEmpty, ContactRemarkSnapshot.validPeer(peer), let ids,
                  ids.count <= 256, Set(ids).count == ids.count, !ids.contains(0) else { return false }
            return name == nil && id == nil && enabled == nil
        case .star, .block:
            return !peer.isEmpty && enabled != nil && name == nil && id == nil && ids == nil
        case .wecomRemark:
            return DirectoryCache.validOpenIM(peer) && name.map(ContactRemarkSnapshot.validRemark) == true &&
                enabled == nil && id == nil && ids == nil
        case .wecomRemove:
            return DirectoryCache.validOpenIM(peer) && name == nil && enabled == nil && id == nil && ids == nil
        }
    }

    func matches(_ read: DirectoryToolSnapshot) -> Bool {
        guard valid(for: read.peer) else { return false }
        switch kind {
        case .create: return read.labels.contains { $0.name == name }
        case .rename: return read.labels.contains { $0.id == id && $0.name == name }
        case .delete: return !read.labels.contains { $0.id == id }
        case .assign: return read.assigned.map { Set($0) == Set(ids ?? []) } == true
        case .star: return read.profile?.starred == enabled
        case .block: return read.profile?.blocked == enabled
        case .wecomRemark: return (read.profile?.remark ?? "") == name
        case .wecomRemove: return false // only an authenticated removal in the OpenIM stream
        }
    }

    func permitted(on read: DirectoryToolSnapshot) -> Bool {
        guard valid(for: read.peer), !matches(read) else { return false }
        if let id, !read.labels.contains(where: { $0.id == id }) { return false }
        switch kind {
        case .create, .rename:
            return (kind != .create || read.labels.count < 4096) && !read.labels.contains { $0.name == name }
        case .assign: return read.assigned != nil && Set(ids ?? []).isSubset(of: Set(read.labels.map(\.id)))
        default: return true
        }
    }
}

struct DirectoryToolAttempt: Codable, Equatable {
    let operation: String
    let peer: String
    let expectedVersion: String
    let change: DirectoryToolChange
    func valid(own: String) -> Bool {
        DirectoryToolChange.validTarget(peer, own: own) && ContactRemarkSnapshot.validVersion(expectedVersion) &&
            TextDelivery.protocolID(for: operation) != 0 && change.valid(for: peer)
    }
}

struct DirectoryToolOutcome: Decodable {
    let operation: String
    let status: GroupEditStatus
    let observed: DirectoryToolSnapshot?
}

/// Sort only presentation rows, never the canonical roster or wire recipients.
struct DirectorySortKey: Comparable {
    private let primary: [UInt8]
    private let label: String
    private let id: String

    static func phonetics(_ source: String, initials: Bool = false) -> [UInt8] {
        let bytes = Array(source.utf8)
        return bytes.withUnsafeBufferPointer { input in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 2048) { output in
                let count = initials
                    ? xm_contact_search_initials(input.baseAddress, input.count, output.baseAddress, output.count)
                    : xm_contact_sort_primary(input.baseAddress, input.count, output.baseAddress, output.count)
                guard count > 0, count <= output.count else { return [1] + bytes }
                return Array(output.prefix(count))
            }
        }
    }

    init(label: String, id: String, pronunciation: String? = nil) {
        primary = Self.phonetics(pronunciation ?? label)
        self.label = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.id = id
    }

    /// A-Z initial used for the contact index; anything else groups under "#".
    var sectionLetter: String {
        for byte in primary {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): return String(UnicodeScalar(byte))
            case UInt8(ascii: "a")...UInt8(ascii: "z"): return String(UnicodeScalar(byte - 32))
            default: continue
            }
        }
        return "#"
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.primary != rhs.primary { return lhs.primary.lexicographicallyPrecedes(rhs.primary) }
        if !lhs.label.utf8.elementsEqual(rhs.label.utf8) { return lhs.label.utf8.lexicographicallyPrecedes(rhs.label.utf8) }
        return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.primary == rhs.primary && lhs.label.utf8.elementsEqual(rhs.label.utf8) && lhs.id.utf8.elementsEqual(rhs.id.utf8)
    }
}

extension Sequence {
    /// Transliterate each label once, not for every pair compared.
    func sortedByDirectoryKey(_ key: (Element) -> DirectorySortKey) -> [Element] {
        map { (key($0), $0) }.sorted { $0.0 < $1.0 }.map { $0.1 }
    }
}

struct OpenIMCustomField: Codable, Hashable, Sendable {
    let title: String
    let value: String
}

struct ContactProfile: Codable, Equatable, Identifiable {
    enum BusinessKind: String, Codable { case official, service, other }
    let id: String
    let displayName: String
    var businessKind: BusinessKind? = nil
    var nickname: String? = nil
    var alias: String? = nil
    var remark: String? = nil
    var labelIds: [UInt32]? = nil
    var pinned: Bool? = nil
    var muted: Bool? = nil
    var folded: Bool? = nil
    var starred: Bool? = nil
    var blocked: Bool? = nil
    var nicknamePinyin: String? = nil
    var remarkPinyin: String? = nil
    var nicknameInitials: String? = nil
    var remarkInitials: String? = nil
    var contactDescription: String? = nil
    var isOpenIM: Bool? = nil
    var openIMRoomSaved: Bool? = nil
    var savedToContacts: Bool? = nil
    var preferenceVersion: String? = nil
    var corpName: String? = nil
    var openIMAppId: String? = nil
    var sex: Int? = nil
    var customInfo: [OpenIMCustomField]? = nil
    var province: String? = nil
    var city: String? = nil
    var country: String? = nil
    var signature: String? = nil
    var source: Int? = nil
    var contactCreateTime: UInt32? = nil
    var friendPrivacy: FriendPrivacy? = nil
    var avatarDigest: String? = nil
    var textStatus: TextStatusSnapshotPayload? = nil
    var finderUsername: String? = nil

    var isWeComContact: Bool { isOpenIM == true || id.hasSuffix("@openim") }

    // Narrow lookup/sync rows omit some flags. An explicit false always wins.
    // Never reuse a pronunciation after its source name changed.
    mutating func fillMissingSearchAndMarks(from other: ContactProfile) {
        guard id == other.id else { return }
        if nickname == other.nickname {
            nicknamePinyin = nicknamePinyin ?? other.nicknamePinyin
            nicknameInitials = nicknameInitials ?? other.nicknameInitials
        }
        if remark == other.remark {
            remarkPinyin = remarkPinyin ?? other.remarkPinyin
            remarkInitials = remarkInitials ?? other.remarkInitials
        }
        contactDescription = contactDescription ?? other.contactDescription
        starred = starred ?? other.starred
        blocked = blocked ?? other.blocked
        folded = folded ?? other.folded
        savedToContacts = savedToContacts ?? other.savedToContacts
        openIMRoomSaved = openIMRoomSaved ?? other.openIMRoomSaved
        textStatus = textStatus ?? other.textStatus
        finderUsername = finderUsername ?? other.finderUsername
    }

    func mergingOpenIMDetails(from previous: ContactProfile?) -> Self {
        guard let previous, previous.id == id, isWeComContact else { return self }
        var fresh = self
        fresh.nickname = nickname ?? previous.nickname
        fresh.fillMissingSearchAndMarks(from: previous)
        fresh.businessKind = businessKind ?? previous.businessKind
        fresh.labelIds = labelIds ?? previous.labelIds
        fresh.pinned = pinned ?? previous.pinned
        fresh.muted = muted ?? previous.muted
        fresh.isOpenIM = isOpenIM ?? previous.isOpenIM
        fresh.corpName = corpName ?? previous.corpName
        fresh.openIMAppId = openIMAppId ?? previous.openIMAppId
        fresh.sex = sex ?? previous.sex
        fresh.customInfo = customInfo ?? previous.customInfo
        fresh.avatarDigest = avatarDigest ?? previous.avatarDigest
        // A cleared remark is a real value. Do not resurrect a prior title.
        return fresh
    }

    var regionText: String? {
        let parts = [province, city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            if let country = country?.trimmingCharacters(in: .whitespacesAndNewlines),
               !country.isEmpty,
               country != "CN",
               country != "中国" {
                return ([country] + parts).joined(separator: " ")
            }
            return parts.joined(separator: " ")
        }
        if let country = country?.trimmingCharacters(in: .whitespacesAndNewlines),
           !country.isEmpty,
           country != "CN" {
            return country
        }
        return nil
    }

    var sourceDescription: String? {
        guard let source, source != 0 else { return nil }
        let passive = source >= 1_000_000
        let scene = abs(source) % 1_000_000
        let base: String? = switch scene {
        case 1: AppLanguage.text("通过搜索QQ号添加")
        case 3: AppLanguage.text("通过搜索微信号添加")
        case 4, 12: AppLanguage.text("通过QQ好友添加")
        case 8, 14: AppLanguage.text("通过群聊添加")
        case 10, 13: AppLanguage.text("通过手机通讯录添加")
        case 15: AppLanguage.text("通过搜索手机号添加")
        case 17: AppLanguage.text("通过名片分享添加")
        case 18: AppLanguage.text("通过附近的人添加")
        case 22, 23, 24, 26, 27, 28, 29: AppLanguage.text("通过摇一摇添加")
        case 25: AppLanguage.text("通过漂流瓶添加")
        case 30: AppLanguage.text("通过扫一扫添加")
        case 31: AppLanguage.text("来自Facebook联系人")
        case 34: AppLanguage.text("通过公众号添加")
        case 48: AppLanguage.text("通过雷达加朋友添加")
        case 58, 59, 60: AppLanguage.text("通过企业微信添加")
        case 76: AppLanguage.text("通过领英添加")
        default: nil
        }
        guard let base else { return nil }
        return (passive && scene != 31) ? AppLanguage.text("对方") + base : base
    }

    var contactCreateTimeText: String? {
        guard let ts = contactCreateTime, ts > 0 else { return nil }
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(ts)))
        guard let year = comps.year, let month = comps.month, let day = comps.day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    var friendPrivacySummary: String? {
        guard let friendPrivacy else { return nil }
        if friendPrivacy.chatsOnly { return AppLanguage.text("仅聊天") }
        var restrictions: [String] = []
        if friendPrivacy.hideMyPosts { restrictions.append(AppLanguage.text("不让他看")) }
        if friendPrivacy.hideTheirPosts { restrictions.append(AppLanguage.text("不看他")) }
        if restrictions.isEmpty {
            return AppLanguage.text("聊天、朋友圈、微信运动等")
        }
        return restrictions.joined(separator: "、")
    }

    var hasValidNames: Bool {
        DirectoryCache.validLabel(displayName) && (nickname.map(DirectoryCache.validLabel) ?? true) &&
            (alias.map(DirectoryCache.validLabel) ?? true) && (remark.map(DirectoryCache.validLabel) ?? true) &&
            (nicknamePinyin.map(DirectoryCache.validLabel) ?? true) && (remarkPinyin.map(DirectoryCache.validLabel) ?? true) &&
            (nicknameInitials.map(DirectoryCache.validLabel) ?? true) &&
            (remarkInitials.map(DirectoryCache.validLabel) ?? true) &&
            (contactDescription.map(DirectoryCache.validLabel) ?? true) &&
            (labelIds?.count ?? 0) <= 256
    }

    var preferredName: String {
        if let remark, DirectoryCache.validLabel(remark) { return remark }
        // Older caches used the alias as a fallback and did not mark remarks
        // separately. Preserve other saved display labels until refreshed.
        if displayName == alias || displayName == id { return nickname ?? id }
        return displayName
    }

    var names: [String] { [preferredName, nickname, alias, corpName].compactMap { $0 } }
}

/// Peer names may be split across a remark, nickname, alias and account ID.
/// Only peer search uses term matching; message excerpts still use a phrase.
struct PeerSearchQuery {
    private let terms: [String]
    private let oversized: Bool
    private let labels: [UInt32: String]

    init(_ input: String, labels source: [ContactLabel] = []) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        oversized = trimmed.utf8.count > 512
        terms = oversized ? [] : trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        labels = terms.isEmpty ? [:] : Dictionary(source.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    var isEmpty: Bool { !oversized && terms.isEmpty }

    /// Search keys are local to this query. Never add private labels or
    /// descriptions to the title, member card, outgoing message or recipient.
    func matchesPeer(_ profile: ContactProfile?, title: String, id: String) -> Bool {
        guard !oversized else { return false }
        if isEmpty { return true }
        var fields = (profile?.names ?? []) + [title, id]
        if let note = profile?.contactDescription { fields.append(note) }
        if let ids = profile?.labelIds { fields += ids.compactMap { labels[$0] } }
        if matches(fields) { return true }
        guard terms.contains(where: { $0.utf8.contains { (65...90).contains($0) || (97...122).contains($0) } }) else { return false }
        func add(_ text: String?, _ full: String?, _ initials: String?) {
            guard let text, !text.isEmpty, text != id else { return }
            for (given, short) in [(full, false), (initials, true)] {
                let key = given?.filter { !$0.isWhitespace } ??
                    String(decoding: DirectorySortKey.phonetics(text, initials: short).dropFirst(), as: UTF8.self)
                if !key.isEmpty { fields.append(key) }
            }
        }
        add(profile?.nickname ?? (profile?.remark == title ? nil : title), profile?.nicknamePinyin, profile?.nicknameInitials)
        add(profile?.remark, profile?.remarkPinyin, profile?.remarkInitials)
        return matches(fields)
    }

    func matches(_ fields: [String]) -> Bool {
        !oversized && terms.allSatisfy { term in
            fields.contains { $0.localizedStandardContains(term) }
        }
    }
}

enum ConversationPickerScope: String, CaseIterable, Identifiable {
    case all, nonGroup, groups
    var id: Self { self }

    func includes(_ chat: Chat) -> Bool {
        if self == .all { return true }
        let isGroup = chat.group || ConversationCategory.peerFamily(chat.id) == 2
        return self == .groups ? isGroup : !isGroup
    }
}

/// Successful lookups are not repeated in the same pass. A failed pair is
/// split into exact single lookups; a failing single gets its own cooldown.
struct DirectoryNameSchedule {
    private(set) var attempted: Set<String> = []
    private(set) var singleOnly: Set<String> = []
    private var retries: [String: ContinuousClock.Instant] = [:]
    private var next: ContinuousClock.Instant?

    func due(at now: ContinuousClock.Instant) -> Bool { next.map { now >= $0 } ?? true }

    func excluded(at now: ContinuousClock.Instant) -> Set<String> {
        attempted.union(retries.lazy.filter { $0.value > now }.map(\.key))
    }

    mutating func completed(_ peers: [String], received: Set<String>, at now: ContinuousClock.Instant) {
        for peer in peers {
            if received.contains(peer) {
                attempted.insert(peer)
                singleOnly.remove(peer)
                retries.removeValue(forKey: peer)
            } else {
                singleOnly.insert(peer)
                if peers.count == 1 { retries[peer] = now + .seconds(30) }
            }
        }
        next = now + .seconds(peers.isEmpty ? 5 : 1)
    }
}

enum ConversationMetadataPass {
    static let maximumPeers = 16
    static let wireLimit = 2

    static func batches(_ peers: [String]) -> [[String]] {
        guard peers.count <= maximumPeers, Set(peers).count == peers.count else { return [] }
        return stride(from: 0, to: peers.count, by: wireLimit).map {
            Array(peers[$0..<min($0 + wireLimit, peers.count)])
        }
    }
}

enum MemberRole: String, Codable {
    case owner, admin

    var title: String { self == .owner ? AppLanguage.text("群主") : AppLanguage.text("管理员") }
}

struct GroupMember: Codable, Equatable, Identifiable {
    let id: String
    let displayName: String
    var role: MemberRole? = nil
    var nickname: String? = nil
    // Bridge-only: the roster verifies membership but contains no detail row.
    var nameNotReported: Bool? = nil
    var displaysNickname: Bool? = nil

    var hasValidNames: Bool {
        DirectoryCache.validLabel(displayName) && (nickname.map(DirectoryCache.validLabel) ?? true) &&
            (nameNotReported == nil || (nameNotReported == true && displayName == id && nickname == nil && displaysNickname != true))
    }
}

struct GroupRoster: Codable, Equatable {
    let room: String
    let version: UInt32
    let complete: Bool
    let members: [GroupMember]

    var validForStorage: Bool {
        GroupCreationDraft.validRoom(room) && members.count <= 10_000 &&
            Set(members.map(\.id)).count == members.count &&
            members.allSatisfy { DirectoryCache.validID($0.id) && $0.hasValidNames && $0.nameNotReported == nil }
    }

    func projectingNames(onto previous: GroupRoster?) -> GroupRoster? {
        guard previous.map({ $0.room == room && $0.version <= version }) ?? true,
              members.count <= 10_000, Set(members.map(\.id)).count == members.count,
              members.allSatisfy({ DirectoryCache.validID($0.id) && $0.hasValidNames &&
                  (complete || $0.nameNotReported == nil) }) else { return nil }
        let retained = previous?.members ?? []
        let old = Dictionary(retained.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var fresh: [GroupMember] = members.map { member in
            if member.nameNotReported == true, let cached = old[member.id] {
                return .init(id: member.id, displayName: cached.displayName, role: member.role, nickname: cached.nickname, displaysNickname: cached.displaysNickname)
            }
            var row = member
            row.nameNotReported = nil
            return row
        }
        if !complete {
            let observed = Set(members.map(\.id))
            // Old names stay useful for search, but partial data cannot
            // prove current membership or carry over elevated roles.
            fresh += retained.filter { !observed.contains($0.id) }.map {
                .init(id: $0.id, displayName: $0.displayName, nickname: $0.nickname, displaysNickname: $0.displaysNickname)
            }
        }
        guard fresh.count <= 10_000 else { return nil }
        return .init(room: room, version: version, complete: complete, members: fresh)
    }
}

/// Per-account, per-version read-only recovery. A new version or verified
/// manual refresh releases a held job; restarting the app does not.
struct GroupRefreshFailure: Codable, Equatable {
    let version: UInt32
    let attempts: Int
    let next: Date?
    var held: Bool { attempts >= 3 }
    func due(at now: Date) -> Bool { !held && (next ?? .distantPast) <= now }
}

/// Only authorized foreground reads. Prefer untried rooms, then retry
/// unresolved versions after 5s/10s. Never retry a group mutation.
struct ForegroundRosterSchedule {
    private struct Attempt {
        var version: UInt32
        var count: Int
        var retryAt: ContinuousClock.Instant?
    }
    private var attempted: [String: Attempt] = [:]
    private var nextAt: ContinuousClock.Instant?
    var nextRetry: ContinuousClock.Instant? { attempted.values.compactMap(\.retryAt).min() }

    mutating func take(_ requirements: [String: UInt32], at now: ContinuousClock.Instant,
                       failures: [String: GroupRefreshFailure] = [:], wall: Date = .now) -> String? {
        attempted = attempted.filter { requirements[$0.key] == $0.value.version }
        for (room, job) in failures where requirements[room] == job.version && attempted[room] == nil {
            let retry: ContinuousClock.Instant? = job.held ? nil :
                now.advanced(by: .seconds(max(0, min(10, job.next?.timeIntervalSince(wall) ?? 0))))
            attempted[room] = Attempt(version: job.version, count: job.attempts, retryAt: retry)
        }
        guard nextAt.map({ now >= $0 }) ?? true else { return nil }
        let rooms = requirements.keys.sorted()
        guard let room = rooms.first(where: { attempted[$0] == nil }) ?? rooms.first(where: {
            attempted[$0]?.retryAt.map { $0 <= now } == true
        }), let version = requirements[room] else { return nil }
        attempted[room] = Attempt(version: version, count: (attempted[room]?.count ?? 0) + 1)
        nextAt = now.advanced(by: .seconds(3))
        return room
    }

    mutating func completed(_ room: String, remaining: UInt32?, at now: ContinuousClock.Instant) {
        guard let last = attempted[room] else { return }
        guard last.version == remaining else { attempted.removeValue(forKey: room); return }
        if last.count < 3 { attempted[room]?.retryAt = now.advanced(by: .seconds(last.count == 1 ? 5 : 10)) }
    }
}

/// v6 keeps only counts and the wrapped checkpoint version on disk. The
/// in-memory baselines share Set storage until a contact or room changes.
struct DirectoryTables: Codable, Equatable, Sendable {
    var baseVersion: Int
    var pendingCount: Int
    var roomCount: Int
    var savedPending: Set<String> = []
    var savedRooms: Set<String> = []

    enum CodingKeys: String, CodingKey { case baseVersion, pendingCount, roomCount }
}

struct DirectoryCache: Codable, Equatable {
    var lastFullSync: Date?
    var cursor = DirectoryCursor()
    var more = false
    var identities: Set<String> = []
    var contacts: [String: ContactProfile] = [:]
    // Retain historical profiles and chats separately from current membership.
    var removedContacts: Set<String>?
    var openIMContactCursor: [UInt8]?
    var openIMLegacyCursor: [UInt8]?
    var openIMRefresh: [String]?

    static func validOpenIMRoom(_ id: String) -> Bool {
        let suffix = "@im.chatroom"
        return validID(id) && id.utf8.count <= 256 && id.hasSuffix(suffix) &&
            id.count > suffix.count && !id.dropLast(suffix.count).contains("@")
    }

    static func validOpenIMRefresh(_ ids: [String]) -> Bool {
        ids.count <= 1024 && Set(ids).count == ids.count &&
            ids.allSatisfy { validOpenIM($0) || validOpenIMRoom($0) }
    }


    static func validOpenIM(_ peer: String) -> Bool {
        let suffix = "@openim"
        return validID(peer) && peer.hasSuffix(suffix) && peer.utf8.count <= 256 &&
            peer.count > suffix.count && !peer.dropLast(suffix.count).contains("@")
    }
    var createdRooms: Set<String>?
    var departedRooms: Set<String>?
    var rosters: [String: GroupRoster] = [:]
    // Inline rosters are legacy data or dirty rooms, never a partial roster.
    var storedRosterVersions: [String: UInt32]?
    func rosterVersion(_ room: String) -> UInt32? {
        rosters[room]?.version ?? storedRosterVersions?[room]
    }
    var rosterRefreshVersions: [String: UInt32]?
    var groupAnnouncements: [String: GroupAnnouncement]?
    var announcementRefreshVersions: [String: UInt32]?
    var rosterFailures: [String: GroupRefreshFailure]?
    var announcementFailures: [String: GroupRefreshFailure]?
    var contactLabels: [ContactLabel]? = nil

    func acceptsRoster(_ roster: GroupRoster) -> Bool {
        guard roster.version >= (rosterVersion(roster.room) ?? 0) else { return false }
        guard let required = rosterRefreshVersions?[roster.room] else { return true }
        return roster.complete && roster.version >= required
    }

    mutating func storeRoster(_ roster: GroupRoster) {
        rosters[roster.room] = roster
        if roster.complete {
            rosterRefreshVersions?.removeValue(forKey: roster.room)
            rosterFailures?.removeValue(forKey: roster.room)
        }
    }

    func acceptsAnnouncement(_ detail: GroupAnnouncement) -> Bool {
        rosterVersion(detail.room) != nil && detail.isValid &&
            detail.version >= (groupAnnouncements?[detail.room]?.version ?? 0) &&
            detail.version >= (announcementRefreshVersions?[detail.room] ?? 0)
    }

    mutating func storeAnnouncement(_ detail: GroupAnnouncement) {
        guard acceptsAnnouncement(detail) else { return }
        var announcements = groupAnnouncements ?? [:]
        announcements[detail.room] = detail
        groupAnnouncements = announcements
        announcementRefreshVersions?.removeValue(forKey: detail.room)
        announcementFailures?.removeValue(forKey: detail.room)
    }

    func validate(sqlite: Bool = false) throws {
        // The legacy monolithic file still has its historical limits. SQLite
        // enforces page and record bounds, not an aggregate contact quota.
        guard sqlite || (identities.count <= 10_000 && contacts.count <= 10_000 &&
                         (removedContacts?.count ?? 0) <= 10_000 && (createdRooms?.count ?? 0) <= 10_000 &&
                         (departedRooms?.count ?? 0) <= 10_000),
              identities.allSatisfy(Self.validID),
              createdRooms?.allSatisfy(GroupCreationDraft.validRoom) ?? true,
              departedRooms?.allSatisfy(GroupCreationDraft.validRoom) ?? true,
              departedRooms?.isDisjoint(with: createdRooms ?? []) ?? true,
              removedContacts?.allSatisfy({
                  ContactRemarkSnapshot.validPeer($0) ||
                  ContactRemarkSnapshot.validBusinessPeer($0) ||
                  Self.validOpenIM($0)
              }) ?? true,
              (openIMContactCursor?.count ?? 0) <= 65_536, (openIMLegacyCursor?.count ?? 0) <= 65_536,
              Self.validOpenIMRefresh(openIMRefresh ?? []),
              contacts.allSatisfy({ $0.key == $0.value.id && Self.validID($0.key) && $0.value.hasValidNames }),
              (contactLabels?.count ?? 0) <= 4_096,
              contactLabels?.allSatisfy(\.isValid) ?? true,
              rosterFailures?.allSatisfy({ rosterRefreshVersions?[$0.key] == $0.value.version &&
                  (1...3).contains($0.value.attempts) && $0.value.held == ($0.value.next == nil) }) ?? true,
              announcementFailures?.allSatisfy({ announcementRefreshVersions?[$0.key] == $0.value.version &&
                  (1...3).contains($0.value.attempts) && $0.value.held == ($0.value.next == nil) }) ?? true,
              rosterRefreshVersions?.allSatisfy({ room, version in
                  GroupCreationDraft.validRoom(room) && version > (rosterVersion(room) ?? 0)
              }) ?? true,
              groupAnnouncements?.allSatisfy({
                  $0.key == $0.value.room && $0.value.isValid && rosterVersion($0.key) != nil
              }) ?? true,
              announcementRefreshVersions?.allSatisfy({
                  GroupCreationDraft.validRoom($0.key) &&
                      $0.value > (groupAnnouncements?[$0.key]?.version ?? 0)
              }) ?? true,
              storedRosterVersions?.keys.allSatisfy(GroupCreationDraft.validRoom) ?? true,
              rosters.allSatisfy({ room, roster in
                  room == roster.room && roster.validForStorage
              }) else { throw InboxError.invalidSnapshot }
    }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 &&
            value.unicodeScalars.allSatisfy {
                !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
            }
    }

    static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 &&
            value.unicodeScalars.allSatisfy {
                $0.properties.generalCategory != .control &&
                    !(0x202A...0x202E).contains($0.value) &&
                    !(0x2066...0x2069).contains($0.value)
            }
    }
}

enum DirectoryStatus: Equatable {
    case ready, loading, partial, updated, failed

    var title: String {
        switch self {
        case .ready: AppLanguage.text("同步通讯录")
        case .loading: AppLanguage.text("正在同步通讯录")
        case .partial: AppLanguage.text("继续同步通讯录")
        case .updated: AppLanguage.text("重新同步通讯录")
        case .failed: AppLanguage.text("同步中断，重试")
        }
    }
}

struct ContactRemarkSnapshot: Decodable, Equatable {
    let remark: String
    let version: String
    let profile: ContactProfile

    var isValid: Bool {
        Self.validPeer(profile.id) && DirectoryCache.validLabel(profile.displayName) &&
            Self.validRemark(remark) && Self.validVersion(version)
    }

    static func validPeer(_ id: String) -> Bool {
        DirectoryCache.validID(id) && id.utf8.count <= 256 && !id.contains("@") && !id.lowercased().hasPrefix("gh_")
    }

    static func validBusinessPeer(_ id: String) -> Bool {
        DirectoryCache.validID(id) && id.utf8.count <= 256 && id.lowercased().hasPrefix("gh_") && !id.contains("@")
            && !["gh_22b87fa7cb3c", "gh_43f2581f6fd6"].contains(id.lowercased())
    }

    static func validRemark(_ value: String) -> Bool {
        value.utf8.count <= 256 && value.trimmingCharacters(in: .whitespacesAndNewlines) == value &&
            FriendDiscovery.validGreeting(value)
    }

    static func validVersion(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum ContactRemarkStatus: String, Codable, Equatable {
    case submitting, confirmed, stale, rejected
    case awaitingReadback = "awaiting_readback"
    case needsReview = "needs_review"
    case notSubmitted = "not_submitted"

    var title: String {
        switch self {
        case .confirmed: AppLanguage.text("备注已同步")
        case .stale: AppLanguage.text("微信上的备注或联系人资料已变化，请核对后再保存。")
        case .awaitingReadback: AppLanguage.text("微信已受理，等待读取新备注。")
        case .submitting, .needsReview: AppLanguage.text("保存结果待确认，不会自动重试。")
        case .rejected: AppLanguage.text("微信未接受此次修改。")
        case .notSubmitted: AppLanguage.text("未提交修改。请重新读取联系人资料。")
        }
    }

    var requiresReadback: Bool { self == .submitting || self == .awaitingReadback || self == .needsReview }
}

struct ContactRemarkResult: Decodable {
    let status: ContactRemarkStatus
    let observed: ContactRemarkSnapshot?
    let approvalRequired: Bool

    init(_ status: ContactRemarkStatus, observed: ContactRemarkSnapshot? = nil, approvalRequired: Bool = false) {
        self.status = status
        self.observed = observed
        self.approvalRequired = approvalRequired
    }

    func checked(for claim: ContactRemarkAttempt) -> Self {
        if let observed, (!observed.isValid || observed.profile.id != claim.peer) { return .init(.needsReview) }
        if status == .confirmed && observed?.remark != claim.desired { return .init(.needsReview) }
        if status == .stale && observed.map({ $0.version != claim.expectedVersion }) != true { return .init(.needsReview) }
        if status == .submitting { return .init(.needsReview) }
        return self
    }
}

struct ContactRemarkAttempt: Codable, Equatable {
    let peer: String
    let operation: String
    let expectedVersion: String
    let desired: String
    var phase: ContactRemarkStatus

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && ContactRemarkSnapshot.validVersion(expectedVersion) &&
            ContactRemarkSnapshot.validRemark(desired) && TextDelivery.protocolID(for: operation) != 0 && phase.requiresReadback
    }
}

@MainActor
protocol ContactRemarkDriver {
    var account: String { get }
    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult
}

struct ContactPrivacySnapshot: Decodable, Equatable {
    let peer: String
    let version: String
    let settings: FriendPrivacy

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && ContactRemarkSnapshot.validVersion(version)
    }
}

enum ContactPrivacyStatus: String, Codable, Equatable {
    case submitting, confirmed, stale, partial, rejected
    case partialPending = "partial_pending"
    case awaitingReadback = "awaiting_readback"
    case needsReview = "needs_review"
    case notSubmitted = "not_submitted"

    var title: String {
        switch self {
        case .confirmed: AppLanguage.text("权限已同步")
        case .stale: AppLanguage.text("微信上的权限已变化，请核对当前设置后再保存。")
        case .partial: AppLanguage.text("微信只接受了部分修改。下方显示的是重新读取的实际设置。")
        case .partialPending: AppLanguage.text("微信只接受了部分修改，重新读取后才能继续设置。")
        case .awaitingReadback: AppLanguage.text("微信已受理，等待读取实际权限。")
        case .submitting, .needsReview: AppLanguage.text("保存结果待确认，不会自动重试。")
        case .rejected: AppLanguage.text("微信未接受此次修改。")
        case .notSubmitted: AppLanguage.text("未提交修改。请重新读取权限。")
        }
    }

    var requiresReadback: Bool {
        self == .submitting || self == .awaitingReadback || self == .needsReview || self == .partialPending
    }
}

struct ContactPrivacyAttempt: Codable, Equatable {
    let peer: String
    let operation: String
    let expectedVersion: String
    let desired: FriendPrivacy
    var phase: ContactPrivacyStatus
    var partialTarget: FriendPrivacy? = nil

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && ContactRemarkSnapshot.validVersion(expectedVersion) &&
            TextDelivery.protocolID(for: operation) != 0 && phase.requiresReadback &&
            ((phase == .partialPending) == (partialTarget != nil))
    }
}

struct ContactPrivacyResult: Decodable {
    let status: ContactPrivacyStatus
    let observed: ContactPrivacySnapshot?
    let approvalRequired: Bool
    let partialTarget: FriendPrivacy?

    init(_ status: ContactPrivacyStatus, observed: ContactPrivacySnapshot? = nil,
         approvalRequired: Bool = false, partialTarget: FriendPrivacy? = nil) {
        self.status = status
        self.observed = observed
        self.approvalRequired = approvalRequired
        self.partialTarget = partialTarget
    }

    func checked(for claim: ContactPrivacyAttempt) -> Self {
        if let observed, (!observed.isValid || observed.peer != claim.peer) { return .init(.needsReview) }
        guard (status == .partialPending) == (partialTarget != nil) else { return .init(.needsReview) }
        switch status {
        case .confirmed where observed?.settings != claim.desired: return .init(.needsReview)
        case .stale where observed.map({ $0.version != claim.expectedVersion }) != true: return .init(.needsReview)
        case .partial where observed == nil: return .init(.needsReview)
        case .submitting: return .init(.needsReview)
        default: return self
        }
    }
}

@MainActor
protocol ContactPrivacyDriver {
    var account: String { get }
    func submitContactPrivacy(_ claim: ContactPrivacyAttempt) async -> ContactPrivacyResult
}

struct ContactRemovalSnapshot: Decodable, Equatable {
    let peer: String
    let version: String
    let member: Bool

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && ContactRemarkSnapshot.validVersion(version)
    }
}

enum ContactRemovalStatus: String, Codable, Equatable {
    case submitting, confirmed, stale, rejected
    case awaitingReadback = "awaiting_readback"
    case needsReview = "needs_review"
    case notSubmitted = "not_submitted"

    var title: String {
        switch self {
        case .confirmed: AppLanguage.text("好友关系已解除，聊天记录仍保留。")
        case .stale: AppLanguage.text("联系人状态已变化，请重新核对。")
        case .rejected: AppLanguage.text("微信未接受此次删除。")
        case .awaitingReadback: AppLanguage.text("微信已受理，等待同步好友状态。")
        case .submitting, .needsReview: AppLanguage.text("删除结果待确认，不会自动重试。")
        case .notSubmitted: AppLanguage.text("未提交删除。请重新读取好友状态。")
        }
    }

    var requiresReadback: Bool { self == .submitting || self == .awaitingReadback || self == .needsReview }
}

struct ContactRemovalAttempt: Codable, Equatable {
    let peer: String
    let operation: String
    let expectedVersion: String
    var phase: ContactRemovalStatus

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && ContactRemarkSnapshot.validVersion(expectedVersion) &&
            TextDelivery.protocolID(for: operation) != 0 && phase.requiresReadback
    }
}

struct ContactRemovalResult: Decodable {
    let status: ContactRemovalStatus
    let observed: ContactRemovalSnapshot?
    let approvalRequired: Bool

    init(_ status: ContactRemovalStatus, observed: ContactRemovalSnapshot? = nil, approvalRequired: Bool = false) {
        self.status = status
        self.observed = observed
        self.approvalRequired = approvalRequired
    }

    func checked(for attempt: ContactRemovalAttempt) -> Self {
        if let observed, (!observed.isValid || observed.peer != attempt.peer) { return .init(.needsReview) }
        if status == .confirmed && observed?.member != false { return .init(.needsReview) }
        if status == .stale && observed.map({ $0.version != attempt.expectedVersion }) != true {
            return .init(.needsReview)
        }
        if status == .submitting { return .init(.needsReview) }
        return self
    }
}

struct ReviewedContactRemovalReceipt: Codable, Equatable {
    let peer: String
    let operation: String
    var status: ContactRemovalStatus

    var isValid: Bool {
        ContactRemarkSnapshot.validPeer(peer) && TextDelivery.protocolID(for: operation) != 0
    }
}

@MainActor
protocol ContactRemovalDriver {
    var account: String { get }
    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult
}

struct GroupCreationDraft: Codable, Equatable {
    let members: [String]
    let name: String?

    init(members: [String], name: String) {
        self.members = members.sorted()
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = title.isEmpty ? nil : title
    }

    var memberKey: [String] { members.map { $0.lowercased() }.sorted() }

    static func validMember(_ id: String, own: String) -> Bool {
        ContactRemarkSnapshot.validPeer(id) && id.caseInsensitiveCompare(Chat.fileTransferID) != .orderedSame &&
            id.lowercased() != own.lowercased() &&
            FriendDiscovery.targetKey(id) != nil
    }

    func isValid(own: String) -> Bool {
        (2...40).contains(members.count) && members == members.sorted() &&
            Set(memberKey).count == members.count &&
            members.allSatisfy { Self.validMember($0, own: own) } &&
            (name.map { DirectoryCache.validLabel($0) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? true)
    }

    static func validRoom(_ room: String) -> Bool {
        DirectoryCache.validID(room) && DirectoryCache.validLabel(room) && room.utf8.count <= 256 &&
            room.hasSuffix("@chatroom") && !room.dropLast(9).isEmpty && !room.dropLast(9).contains("@")
    }
}

struct GroupCreationAttempt: Codable, Equatable, Identifiable {
    let operation: String
    let draft: GroupCreationDraft
    var id: String { operation }
}

enum GroupCreationStatus: String, Codable {
    case created, rejected
    case needsReview = "needs_review"
    case notSubmitted = "not_submitted"
}

struct ReviewedGroupCreation: Codable, Equatable {
    let operation: String
    let fingerprint: String
    var status: GroupCreationStatus

    static func fingerprint(_ draft: GroupCreationDraft) -> String {
        ForwardedRecord.hash(Data((draft.members.joined(separator: "\u{0}") + "\u{0}\u{0}" + (draft.name ?? "")).utf8))
    }

    var isValid: Bool {
        UUID(uuidString: operation) != nil && TextDelivery.protocolID(for: operation) != 0 &&
            AttachedFile.validDigest(fingerprint)
    }
}

struct GroupCreationResult: Decodable {
    let status: GroupCreationStatus
    let operation: String?
    let roomID: String?
    let name: String?
    let reportedMembers: Int?
    let approvalRequired: Bool

    init(_ status: GroupCreationStatus, operation: String? = nil, roomID: String? = nil,
         name: String? = nil, reportedMembers: Int? = nil, approvalRequired: Bool = false) {
        self.status = status
        self.operation = operation
        self.roomID = roomID
        self.name = name
        self.reportedMembers = reportedMembers
        self.approvalRequired = approvalRequired
    }

    func checked(for attempt: GroupCreationAttempt) -> Self {
        guard operation == attempt.operation else { return .init(.needsReview) }
        if status == .created {
            guard let roomID, GroupCreationDraft.validRoom(roomID), let reportedMembers,
                  (0...attempt.draft.members.count).contains(reportedMembers), !approvalRequired,
                  name.map({ DirectoryCache.validLabel($0) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }) ?? true
            else { return .init(.needsReview) }
        } else if roomID != nil || name != nil || reportedMembers != nil {
            return .init(.needsReview)
        }
        return self
    }
}

@MainActor
protocol GroupCreationDriver {
    var account: String { get }
    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult
}

enum GroupChangeKind: String, Codable, CaseIterable, Identifiable {
    case rename
    case add = "add_members"
    case remove = "remove_members"
    case myName = "my_name"
    case publishAnnouncement = "set_announcement"
    case clearAnnouncement = "clear_announcement"
    case leave

    var editsAnnouncement: Bool { self == .clearAnnouncement || self == .publishAnnouncement }
    var editsText: Bool { self == .rename || self == .myName }
    var picksMembers: Bool { self == .add || self == .remove }
    var destructive: Bool { self == .remove || self == .clearAnnouncement || self == .leave }

    var id: Self { self }
    var title: String {
        switch self {
        case .rename: AppLanguage.text("修改群名称")
        case .add: AppLanguage.text("添加成员")
        case .remove: AppLanguage.text("移除成员")
        case .myName: AppLanguage.text("我在本群的昵称")
        case .publishAnnouncement: AppLanguage.text("发布群公告")
        case .clearAnnouncement: AppLanguage.text("清空群公告")
        case .leave: AppLanguage.text("退出群聊")
        }
    }
    var symbol: String {
        switch self {
        case .rename: "pencil.line"
        case .add: "person.badge.plus"
        case .remove: "person.badge.minus"
        case .myName: "person.text.rectangle"
        case .publishAnnouncement, .clearAnnouncement: "megaphone"
        case .leave: "rectangle.portrait.and.arrow.right"
        }
    }
}

struct GroupChange: Codable, Equatable {
    let kind: GroupChangeKind
    let room: String
    let name: String?
    let members: [String]

    init(_ kind: GroupChangeKind, room: String, name: String? = nil, members: [String] = []) {
        self.kind = kind
        self.room = room
        self.name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.members = members.sorted()
    }

    static func validRemark(_ text: String) -> Bool {
        text.utf8.count <= 256 && (text.isEmpty || DirectoryCache.validLabel(text))
    }

    static func validPublication(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.count <= 2000 &&
            text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !text.contains("\r") && !text.contains("\t") && GroupManagementSnapshot.validAnnouncement(text)
    }

    func isValid(own: String) -> Bool {
        guard GroupCreationDraft.validRoom(room) else { return false }
        if kind == .publishAnnouncement { return members.isEmpty && name.map(Self.validPublication) == true }
        if kind.editsText {
            return members.isEmpty && name.map {
                (DirectoryCache.validLabel($0) || (kind == .myName && $0.isEmpty)) &&
                    $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
            } == true
        }
        if !kind.picksMembers { return name == nil && members.isEmpty }
        return name == nil && (1...40).contains(members.count) && members == members.sorted() &&
            Set(members.map { $0.lowercased() }).count == members.count &&
            members.allSatisfy {
                if kind == .add { return GroupCreationDraft.validMember($0, own: own) }
                return DirectoryCache.validID($0) && DirectoryCache.validLabel($0) && $0.utf8.count <= 256 &&
                    !$0.contains("@") && $0.lowercased() != own.lowercased()
            }
    }

    var wire: [String: Any] {
        var payload: [String: Any] = ["action": kind.rawValue, "groupId": room]
        if kind == .rename { payload["name"] = name }
        if kind == .myName { payload["displayName"] = name }
        if kind == .publishAnnouncement { payload["text"] = name }
        if kind.picksMembers { payload["members"] = members }
        return payload
    }
}

struct GroupAnnouncement: Codable, Equatable {
    let room: String
    let version: UInt32
    let text: String
    let publishedAt: UInt32

    var isValid: Bool { GroupCreationDraft.validRoom(room) && GroupManagementSnapshot.validAnnouncement(text) }
}

struct GroupQRCodePayload: Codable, Hashable, Sendable {
    let room: String
    let imageBase64: String
    let footerWording: String?
    let revokeId: String?
    let revokeWording: String?
}

struct GroupManagementSnapshot: Decodable, Equatable {
    let room: String
    let version: String
    let title: String?
    var remark: String? = nil
    var savedToContacts: Bool? = nil
    let roster: GroupRoster
    let canRemove: Bool
    var myName: String? = nil
    var announcement: String? = nil
    var announcementDetail: GroupAnnouncement? = nil

    static func validAnnouncement(_ text: String) -> Bool {
        text.utf8.count <= 16_384 && text.unicodeScalars.allSatisfy {
            ($0.properties.generalCategory != .control || [9, 10, 13].contains($0.value)) &&
                !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
        }
    }

    func valid(for target: String, own: String) -> Bool {
        room == target && GroupCreationDraft.validRoom(room) && ContactRemarkSnapshot.validVersion(version) &&
            (title.map { DirectoryCache.validLabel($0) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? true) &&
            (myName.map { $0.isEmpty || (DirectoryCache.validLabel($0) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? true) &&
            (announcement.map(Self.validAnnouncement) ?? true) &&
            (announcementDetail.map { $0.room == room && $0.isValid && $0.text == announcement } ?? true) &&
            roster.room == room && roster.complete && (1...10_000).contains(roster.members.count) &&
            roster.members.filter({ $0.role == .owner }).count <= 1 &&
            Set(roster.members.map(\.id)).count == roster.members.count &&
            roster.members.allSatisfy({ DirectoryCache.validID($0.id) && DirectoryCache.validLabel($0.id) &&
                $0.id.utf8.count <= 256 && $0.hasValidNames }) &&
            roster.members.contains(where: { $0.id == own && (!canRemove || $0.role != nil) })
    }

    func matches(_ change: GroupChange) -> Bool {
        guard change.room == room else { return false }
        let ids = Set(roster.members.map(\.id))
        switch change.kind {
        case .rename: return change.name != nil && title == change.name
        case .add: return change.members.allSatisfy(ids.contains)
        case .remove: return !change.members.contains(where: ids.contains)
        case .myName: return change.name != nil && myName == change.name
        case .publishAnnouncement: return change.name != nil && announcement == change.name
        case .clearAnnouncement: return announcement == ""
        case .leave: return false // Only explicit departure evidence confirms leave.
        }
    }

    func canRemoveMember(_ member: GroupMember, own: String) -> Bool {
        guard canRemove, GroupChange(.remove, room: room, members: [member.id]).isValid(own: own) else { return false }
        return roster.members.first(where: { $0.id == own })?.role == .owner || member.role == nil
    }

    func permits(_ change: GroupChange, own: String) -> Bool {
        guard change.isValid(own: own), change.room == room, !matches(change) else { return false }
        let byID = Set(roster.members.map(\.id))
        switch change.kind {
        case .rename, .myName, .leave: return true
        case .publishAnnouncement: return canRemove && announcement != nil
        case .clearAnnouncement: return canRemove && announcement?.isEmpty == false
        case .add: return !change.members.contains(where: byID.contains)
        case .remove:
            let wanted = Set(change.members)
            let selected = roster.members.filter { wanted.contains($0.id) }
            return selected.count == wanted.count && selected.allSatisfy { canRemoveMember($0, own: own) }
        }
    }
}

struct GroupManagementRead: Decodable {
    let snapshot: GroupManagementSnapshot?
    let departedRoom: String?
}

struct GroupEditAttempt: Codable, Equatable {
    let operation: String
    let expectedVersion: String
    let change: GroupChange

    func isValid(own: String) -> Bool {
        TextDelivery.protocolID(for: operation) != 0 &&
            ContactRemarkSnapshot.validVersion(expectedVersion) && change.isValid(own: own)
    }
}

enum GroupEditStatus: String, Decodable {
    case confirmed, stale, rejected
    case notSubmitted = "not_submitted"
    case needsReview = "needs_review"

    var title: String {
        switch self {
        case .confirmed: AppLanguage.text("已核对：更改已生效")
        case .stale: AppLanguage.text("群资料已变化，请重新核对后再确认。")
        case .rejected: AppLanguage.text("微信未接受此次更改。")
        case .notSubmitted: AppLanguage.text("未提交更改。请更新群资料并检查所选成员。")
        case .needsReview: AppLanguage.text("更改结果待核对，不会自动重试。")
        }
    }
}

struct GroupEditResult: Decodable {
    let status: GroupEditStatus
    let operation: String?
    let observed: GroupManagementSnapshot?
    let approvalRequired: Bool
    let departedRoom: String?

    init(_ status: GroupEditStatus, operation: String? = nil, observed: GroupManagementSnapshot? = nil,
         approvalRequired: Bool = false, departedRoom: String? = nil) {
        self.status = status
        self.operation = operation
        self.observed = observed
        self.approvalRequired = approvalRequired
        self.departedRoom = departedRoom
    }

    func checked(for attempt: GroupEditAttempt, own: String) -> Self {
        guard operation == attempt.operation,
              observed?.valid(for: attempt.change.room, own: own) ?? true else { return .init(.needsReview) }
        if let departedRoom {
            guard status == .confirmed, attempt.change.kind == .leave, departedRoom == attempt.change.room,
                  observed == nil, !approvalRequired else { return .init(.needsReview) }
            return self
        }
        switch status {
        case .confirmed:
            guard observed?.matches(attempt.change) == true, !approvalRequired else { return .init(.needsReview) }
        case .stale:
            guard observed != nil, !approvalRequired else { return .init(.needsReview) }
        case .rejected, .notSubmitted:
            guard observed == nil else { return .init(.needsReview) }
        case .needsReview: break
        }
        return self
    }
}

@MainActor
protocol GroupEditDriver {
    var account: String { get }
    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult
}

enum ThreadPreferenceKind: String, Codable, Identifiable {
    case mute, pin, fold
    var id: Self { self }
    var title: String {
        switch self {
        case .mute: AppLanguage.text("消息免打扰")
        case .pin: AppLanguage.text("置顶聊天")
        case .fold: AppLanguage.text("折叠会话")
        }
    }
    var symbol: String {
        switch self { case .mute: "bell.slash"; case .pin: "pin"; case .fold: "tray.2" }
    }

    func action(_ enabled: Bool) -> String {
        switch (self, enabled) {
        case (.mute, true): AppLanguage.text("开启免打扰")
        case (.mute, false): AppLanguage.text("关闭免打扰")
        case (.pin, true): AppLanguage.text("置顶聊天")
        case (.pin, false): AppLanguage.text("取消置顶")
        case (.fold, true): AppLanguage.text("折叠会话")
        case (.fold, false): AppLanguage.text("移出折叠会话")
        }
    }
}

struct ThreadPreferences: Codable, Equatable {
    let thread: String
    let version: String
    let pinned: Bool?
    let muted: Bool?
    let groupFolded: Bool?
    let canPin: Bool
    let canMute: Bool
    var directFolded: Bool? = nil
    var canFold: Bool? = nil
    var folded: Bool? { groupFolded ?? directFolded }

    static func validThread(_ id: String) -> Bool {
        GroupCreationDraft.validRoom(id)
            || ContactRemarkSnapshot.validPeer(id)
            || ContactRemarkSnapshot.validBusinessPeer(id)
            || DirectoryCache.validOpenIM(id)
            || (id.hasSuffix("@weclaw") && id.count > 7 && id.utf8.count <= 256 && !id.contains(where: \.isWhitespace))
    }

    func valid(for threadID: String, own: String) -> Bool {
        threadID == thread && Self.validThread(thread) && thread.lowercased() != own.lowercased() &&
            ContactRemarkSnapshot.validVersion(version) &&
            (!canPin || pinned != nil) && (!canMute || muted != nil) &&
            (canFold != true || (folded != nil && (folded == true || muted == true))) &&
            (thread.hasSuffix("@chatroom") ? (directFolded == nil && ((!canMute && !canPin) || groupFolded != nil)) : groupFolded == nil)
    }

    func value(_ kind: ThreadPreferenceKind) -> Bool? {
        switch kind { case .mute: muted; case .pin: pinned; case .fold: folded }
    }
    func supports(_ kind: ThreadPreferenceKind) -> Bool {
        switch kind {
        case .mute: canMute
        case .pin: canPin
        case .fold: canFold == true && (folded == true || muted == true)
        }
    }

    func unfolds(_ kind: ThreadPreferenceKind, to enabled: Bool) -> Bool {
        folded == true && ((kind == .pin && enabled) || (kind == .mute && !enabled))
    }

    func matches(_ attempt: ThreadPreferenceAttempt) -> Bool {
        attempt.thread == thread && value(attempt.kind) == attempt.value &&
            (!attempt.requireUnfold || folded == false) &&
            (attempt.kind != .fold || !attempt.value || (pinned == false && muted == true))
    }
}

struct ThreadPreferenceAttempt: Codable, Equatable {
    let thread: String
    let operation: String
    let expectedVersion: String
    let kind: ThreadPreferenceKind
    let value: Bool
    let requireUnfold: Bool

    func valid(own: String) -> Bool {
        ThreadPreferences.validThread(thread) && thread.lowercased() != own.lowercased() &&
            TextDelivery.protocolID(for: operation) != 0 && ContactRemarkSnapshot.validVersion(expectedVersion) &&
            (!requireUnfold || ((thread.hasSuffix("@chatroom") || DirectoryCache.validOpenIM(thread)) && kind == .pin && value) ||
             (kind == .mute && !value))
    }
}

struct ThreadPreferenceResult: Decodable {
    let operation: String?
    let status: GroupEditStatus
    let observed: ThreadPreferences?
    let approvalRequired: Bool

    init(_ status: GroupEditStatus, operation: String? = nil, observed: ThreadPreferences? = nil,
         approvalRequired: Bool = false) {
        self.operation = operation
        self.status = status
        self.observed = observed
        self.approvalRequired = approvalRequired
    }

    func checked(for attempt: ThreadPreferenceAttempt, own: String) -> Self {
        guard operation == attempt.operation,
              observed?.valid(for: attempt.thread, own: own) ?? true
        else { return .init(.needsReview) }
        switch status {
        case .confirmed:
            guard observed?.matches(attempt) == true, !approvalRequired else { return .init(.needsReview) }
        case .stale:
            guard observed != nil, !approvalRequired else { return .init(.needsReview) }
        case .notSubmitted, .rejected:
            guard observed == nil else { return .init(.needsReview) }
        case .needsReview: break
        }
        return self
    }
}

@MainActor
protocol ThreadPreferenceDriver {
    var account: String { get }
    func submitThreadPreference(_ attempt: ThreadPreferenceAttempt) async -> ThreadPreferenceResult
}

struct ConversationReadBoundary: Codable, Equatable {
    let thread: String
    let serverID: String
    let throughTime: UInt32

    static func validThread(_ thread: String) -> Bool {
        if ThreadPreferences.validThread(thread) && !DirectoryCache.validOpenIM(thread) { return true }
        return DirectoryCache.validOpenIMRoom(thread)
    }

    func valid(own: String) -> Bool {
        guard Self.validThread(thread), thread.lowercased() != own.lowercased(),
              let id = UInt64(serverID), String(id) == serverID else { return false }
        return id > 0 && throughTime > 0
    }

    var wire: [String: Any] { ["thread":thread, "serverId":serverID, "throughTime":throughTime] }
}

enum ConversationReadStatus: String, Codable {
    case submitting, accepted, rejected
    case needsReview = "needs_review"
    case notSubmitted = "not_submitted"

    var message: String {
        switch self {
        case .accepted: AppLanguage.text("已标为本机已读，微信已接收同步通知。")
        case .rejected: AppLanguage.text("已标为本机已读，但微信未接受同步通知。")
        case .submitting, .needsReview: AppLanguage.text("本机已读；微信端结果待确认，不会重复提交。")
        case .notSubmitted: AppLanguage.text("未发送已读通知。请在会话仍打开且账户已连接时重试。")
        }
    }
}

struct ConversationReadAttempt: Codable, Equatable {
    let operation: String
    let boundary: ConversationReadBoundary
    var status: ConversationReadStatus
    // IDs are opaque. Keep every prior result at the high-water second,
    // including uncertain submissions, not just the numerically largest ID.
    var sameSecond: [String: ConversationReadStatus]? = nil

    func result(for other: ConversationReadBoundary) -> ConversationReadStatus? {
        guard boundary.thread == other.thread, boundary.throughTime == other.throughTime else { return nil }
        return boundary.serverID == other.serverID ? status : sameSecond?[other.serverID]
    }

    func covers(_ other: ConversationReadBoundary) -> Bool {
        guard boundary.thread == other.thread else { return false }
        if boundary.throughTime != other.throughTime { return boundary.throughTime > other.throughTime }
        return result(for: other) != nil
    }

    func isValid(own: String) -> Bool {
        boundary.valid(own: own) && TextDelivery.protocolID(for: operation) != 0 &&
        (sameSecond ?? [:]).allSatisfy { id, result in
            id != boundary.serverID && result != .submitting &&
                UInt64(id).map { $0 > 0 && String($0) == id } == true
        }
    }
}

struct ConversationReadResult: Decodable {
    let operation: String?
    let boundary: ConversationReadBoundary?
    let status: ConversationReadStatus
    let approvalRequired: Bool

    init(_ status: ConversationReadStatus, operation: String? = nil,
         boundary: ConversationReadBoundary? = nil, approvalRequired: Bool = false) {
        self.operation = operation
        self.boundary = boundary
        self.status = status
        self.approvalRequired = approvalRequired
    }

    func checked(for attempt: ConversationReadAttempt) -> Self {
        guard boundary == attempt.boundary, operation == attempt.operation,
              status != .submitting, status != .accepted || !approvalRequired else { return .init(.needsReview) }
        return self
    }
}

@MainActor
protocol ConversationReadDriver {
    var account: String { get }
    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult
}
