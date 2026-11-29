import Foundation

struct FriendDiscovery: Codable, Equatable {
    let query: String
    let peer: String
    let reference: String?
    let validForSeconds: UInt32

    var isValid: Bool {
        guard Self.validQuery(query), Self.validIdentity(peer) else { return false }
        guard let reference else { return validForSeconds == 0 }
        return validForSeconds == 600 && Self.targetKey(peer) != nil && reference.utf8.count == 32 &&
            reference.utf8.allSatisfy { Self.idByte($0) }
    }

    private static func idByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
    }

    static func validQuery(_ value: String) -> Bool {
        (1...512).contains(value.utf8.count) && value.utf8.allSatisfy(idByte)
    }

    static func targetKey(_ peer: String) -> String? {
        guard validIdentity(peer) else { return nil }
        let inner = peer.hasSuffix("@stranger") ? String(peer.dropLast(9)) : peer
        return inner.isEmpty || inner.contains("@") ? nil : inner.lowercased()
    }

    private static func validIdentity(_ value: String) -> Bool {
        (1...512).contains(value.utf8.count) &&
            !value.unicodeScalars.contains { forbidden($0) || CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    static func validGreeting(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.unicodeScalars.contains(where: forbidden)
    }

    private static func forbidden(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control || [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
            (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}

struct FriendPrivacy: Codable, Equatable, Sendable {
    var chatsOnly = false
    var hideMyPosts = false
    var hideTheirPosts = false

    var selectionWire: [String: Bool] {
        ["chatsOnly": chatsOnly, "hideMyPosts": hideMyPosts, "hideTheirPosts": hideTheirPosts]
    }

    var wire: [String: Bool]? {
        guard chatsOnly || hideMyPosts || hideTheirPosts else { return nil }
        return ["chats_only": chatsOnly, "hide_my_posts": hideMyPosts, "hide_their_posts": hideTheirPosts]
    }
}

enum FriendRequestOutcome: String, Codable, Equatable {
    case submitting, accepted, rejected, notSubmitted, needsReview

    var blocksAnotherRequest: Bool {
        self == .submitting || self == .accepted || self == .needsReview
    }

    var title: String {
        switch self {
        case .submitting, .needsReview: String(localized: "申请结果待确认")
        case .accepted: String(localized: "微信已接受申请，等待对方处理")
        case .rejected: String(localized: "微信未接受申请")
        case .notSubmitted: String(localized: "申请未提交")
        }
    }
}

enum FriendIssue: Error { case unavailable, noUsableMatch }

struct ReviewedFriendSend: Equatable {
    let operation: String
    let fingerprint: String

    init?(operation: String, peer: String, greeting: String) {
        guard TextDelivery.protocolID(for: operation) != 0, FriendDiscovery.targetKey(peer) != nil,
              FriendDiscovery.validGreeting(greeting) else { return nil }
        self.operation = operation
        fingerprint = ForwardedRecord.hash(Data((peer + "\u{0}" + greeting).utf8))
    }
}

/// The verification ticket and greeting are never written here. The journal is
/// an account-scoped admission fence and local receipt history, not a claim of
/// current friendship or the complete account's friend-request list.
@MainActor
final class FriendRequestJournal {
    struct Record: Codable, Equatable, Identifiable {
        let operation: String
        let peer: String
        let submittedAt: UInt32
        var outcome: FriendRequestOutcome
        var reviewFingerprint: String? = nil

        var id: String { operation }
        var key: String? { FriendDiscovery.targetKey(peer) }
        var date: Date { Date(timeIntervalSince1970: Double(submittedAt)) }
    }

    private struct Document: Codable {
        let account: String
        let records: [Record]
    }

    private let account: String
    private let disk: any InboxPersistence
    private let database: SQLiteInbox?
    private var persistedRows: [SQLiteInbox.LocalRecord] = []
    private(set) var records: [Record] = []

    init(account: String, disk: any InboxPersistence, database: SQLiteInbox? = nil) throws {
        self.account = account
        self.disk = disk
        self.database = database
        let saved = try database?.localRecords(account, .friendRequests)
        let doc: Document
        if let saved {
            let decoded = try saved.map { row in
                let record = try JSONDecoder().decode(Record.self, from: row.value)
                guard record.operation == row.key else { throw FriendIssue.unavailable }
                return record
            }
            doc = .init(account: account, records: decoded)
        } else if let bytes = try disk.load() {
            doc = try JSONDecoder().decode(Document.self, from: bytes)
        } else {
            doc = .init(account: account, records: [])
        }
        let keys = doc.records.compactMap(\.key)
        guard doc.account == account, doc.records.count <= 512,
              keys.count == doc.records.count,
              !keys.contains(account.lowercased()),
              Set(doc.records.map(\.operation)).count == doc.records.count,
              doc.records.allSatisfy({
                  $0.submittedAt != 0 && TextDelivery.protocolID(for: $0.operation) != 0 &&
                    ($0.reviewFingerprint.map(AttachedFile.validDigest) ?? true)
              }),
              Dictionary(grouping: doc.records, by: \.key).values.allSatisfy({ records in
                  records.dropFirst().allSatisfy { $0.reviewFingerprint != nil && !$0.outcome.blocksAnotherRequest }
              }) else { throw FriendIssue.unavailable }
        if let database {
            if let saved {
                persistedRows = saved
            } else {
                let rows = try Self.sqlRows(doc.records)
                guard try database.importLocalRecords(account, .friendRequests, rows: rows)
                else { throw InboxError.conflictingReplay }
                persistedRows = rows
            }
        }
        records = doc.records
    }

    func record(for peer: String) -> Record? {
        guard let key = FriendDiscovery.targetKey(peer) else { return nil }
        return records.first { $0.key == key }
    }

    func reviewedRecord(operation: String) -> Record? {
        records.first { $0.operation == operation && $0.reviewFingerprint != nil }
    }

    func begin(peer: String, reviewed: ReviewedFriendSend? = nil, now: Date = Date()) throws -> Record {
        let stamp = now.timeIntervalSince1970.rounded(.down)
        guard let key = FriendDiscovery.targetKey(peer), key != account.lowercased(),
              record(for: peer)?.outcome.blocksAnotherRequest != true,
              stamp.isFinite, (1...Double(UInt32.max)).contains(stamp) else { throw FriendIssue.unavailable }
        let record = Record(operation: reviewed?.operation ?? UUID().uuidString.lowercased(), peer: peer,
                            submittedAt: UInt32(stamp), outcome: .submitting, reviewFingerprint: reviewed?.fingerprint)
        let remainder = records.filter { $0.key != key || $0.reviewFingerprint != nil }
        guard remainder.count < 512, TextDelivery.protocolID(for: record.operation) != 0,
              !records.contains(where: { $0.operation == record.operation }) else { throw FriendIssue.unavailable }
        try commit([record] + remainder)
        return record
    }

    func finish(_ record: Record, outcome: FriendRequestOutcome) throws {
        guard outcome != .submitting, let index = records.firstIndex(of: record),
              records[index].outcome == .submitting else { throw FriendIssue.unavailable }
        var next = records
        next[index].outcome = outcome
        try commit(next)
    }

    private static func sqlRows(_ records: [Record]) throws -> [SQLiteInbox.LocalRecord] {
        try records.map { try .init(key: $0.operation, record: $0) }
    }

    private func commit(_ next: [Record]) throws {
        if let database {
            let rows = try Self.sqlRows(next)
            try database.changeLocalRecords(account, .friendRequests, from: persistedRows, to: rows)
            persistedRows = rows
        } else {
            try disk.save(JSONEncoder().encode(Document(account: account, records: next)))
        }
        records = next
    }
}

enum FriendRequestDirection: String, Codable, CaseIterable, Identifiable {
    case all, incoming, outgoing
    var id: Self { self }

    func includes(_ event: IncomingFriendEvent) -> Bool {
        self == .all || event.incoming == (self == .incoming)
    }
}

/// The review queue freezes identity, not the private verification packet.
struct FriendAcceptanceSelection: Equatable {
    let peer: String
    let serverID: String
    let sourceHash: String

    init(_ event: IncomingFriendEvent) {
        peer = event.peer
        serverID = event.serverID
        sourceHash = event.sourceHash
    }

    var admissionKey: String { ForwardedRecord.hash(Data((peer + "\u{0}" + serverID + "\u{0}" + sourceHash).utf8)) }
}

struct FriendHistoryDeletion: Equatable {
    let account: String
    let peerKey: String
    let versions: [FriendAcceptanceSelection]

    var count: Int { versions.count }
}

enum FriendHistoryDeletionResult: Equatable {
    case deleted, changed, accepting, storageUnavailable, replayLimit

    var failureMessage: String? {
        switch self {
        case .deleted: nil
        case .changed: String(localized: "申请记录已变化，请重新核对后再删除。")
        case .accepting: String(localized: "正在接受这位用户的申请，请等提交结束后再删除。")
        case .storageUnavailable: String(localized: "本机无法保存更改，申请记录未删除。")
        case .replayLimit: String(localized: "本机防止旧记录重新出现的存储已达上限，申请记录未删除。")
        }
    }
}

struct IncomingFriendEvent: Codable, Equatable, Identifiable {
    static let maxAge: TimeInterval = 259_200
    static let maxPacket = 32 * 1024

    let peer: String
    let serverID: String
    let timestamp: UInt32
    let greeting: String
    let incoming: Bool
    let eligible: Bool
    let sourceHash: String
    var protectedPacket: Data?

    var id: String { peer + "\u{0}" + serverID }
    var peerKey: String? { FriendDiscovery.targetKey(peer) }
    var date: Date { Date(timeIntervalSince1970: Double(timestamp)) }
    // A local deletion survives overlapping sync without retaining the
    // greeting, verification material, or plaintext identity of the row.
    var replayIdentity: String? {
        peerKey.map { ForwardedRecord.hash(Data(($0 + "\u{0}" + serverID).utf8)) }
    }

    var isValid: Bool {
        guard peerKey != nil, TextDelivery.validServerID(serverID), timestamp != 0,
              FriendDiscovery.validGreeting(greeting), Self.validFingerprint(sourceHash),
              !eligible || incoming else { return false }
        if let protectedPacket {
            return eligible && !protectedPacket.isEmpty && protectedPacket.count <= Self.maxPacket &&
                ForwardedRecord.hash(protectedPacket) == sourceHash
        }
        return true
    }

    func fresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - Double(timestamp)
        return age.isFinite && (0...Self.maxAge).contains(age)
    }

    func sameEvent(as other: Self) -> Bool {
        var a = self
        var b = other
        a.protectedPacket = nil
        b.protectedPacket = nil
        return a == b
    }

    static func ordered(_ left: Self, _ right: Self) -> Bool {
        if left.timestamp != right.timestamp { return left.timestamp > right.timestamp }
        if let a = UInt64(left.serverID), let b = UInt64(right.serverID), a != b { return a > b }
        return left.peer < right.peer
    }

    static func validFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct FriendAcceptanceRecord: Codable, Equatable {
    let peer: String
    let serverID: String
    let sourceHash: String
    let operation: String
    var outcome: FriendRequestOutcome

    var peerKey: String? { FriendDiscovery.targetKey(peer) }

    func matches(_ event: IncomingFriendEvent) -> Bool {
        peer == event.peer && serverID == event.serverID && sourceHash == event.sourceHash
    }

    var isValid: Bool {
        peerKey != nil && TextDelivery.validServerID(serverID) && IncomingFriendEvent.validFingerprint(sourceHash) &&
            TextDelivery.protocolID(for: operation) != 0
    }
}

@MainActor
protocol FriendAcceptanceDriver {
    var account: String { get }
    func submitFriendAcceptance(_ record: FriendAcceptanceRecord,
                                request: IncomingFriendEvent, privacy: FriendPrivacy) async -> FriendRequestOutcome
}
