import Foundation

struct StickerPackRow: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let caption: String
    let eligible: Bool
    var hasIcon: Bool? = nil

    var title: String { name.isEmpty ? "表情包" : name }
    var displayTitle: String { name.isEmpty ? AppLanguage.text("表情包") : name }
    var isValid: Bool {
        StickerLibraryEdit.validPack(id) && name.utf8.count <= 512 && caption.utf8.count <= 2048 &&
            (name + caption).unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

struct StickerPackEntry: Decodable, Identifiable, Equatable {
    let id: String
    let isLoadable: Bool
    var caption: String? = nil
}

enum StickerLibraryReadIssue: Error {
    case serviceRejected(Int32)
}

struct StickerLibraryResult: Decodable {
    let saved: [String]?
    let packs: [StickerPackRow]?
    let addedFeed: Bool?
    let complete: Bool?
    let detail: StickerPackRow?
    let isAdded: Bool?
    let entries: [StickerPackEntry]?
    let mutation: StickerLibraryOutcome?

    var isValid: Bool {
        (saved.map(Self.validSaved) ?? true) &&
            (packs.map { rows in rows.count <= 1024 && Set(rows.map(\.id)).count == rows.count && rows.allSatisfy(\.isValid) } ?? true) &&
            (entries.map { items in items.count <= 1024 && Set(items.map(\.id)).count == items.count &&
                items.allSatisfy { AttachedSticker.validDigest($0.id) } } ?? true) &&
            (detail?.isValid ?? true)
    }

    static func validSaved(_ ids: [String]) -> Bool {
        ids.count <= 1024 && Set(ids).count == ids.count && ids.allSatisfy(AttachedSticker.validDigest)
    }
}

enum StickerLibraryOutcome: String, Codable {
    case accepted, rejected
    case notSubmitted = "not_submitted"
    case needsReview = "needs_review"

    var title: String {
        switch self {
        case .accepted: AppLanguage.text("已同步")
        case .rejected: AppLanguage.text("服务端拒绝了此操作")
        case .notSubmitted: AppLanguage.text("未提交。请刷新列表后检查。")
        case .needsReview: AppLanguage.text("结果待确认。请刷新列表，勿重复操作。")
        }
    }
}

enum StickerLibraryEdit: Codable, Equatable {
    case save(String), remove(String), move(String, after: String?), pack(String, added: Bool), archive(String)

    var id: String {
        switch self {
        case .save(let id), .remove(let id), .move(let id, _), .pack(let id, _), .archive(let id): id
        }
    }

    var key: String {
        switch self {
        case .pack(let id, _), .archive(let id): "pack:" + id
        default: "saved:" + id
        }
    }

    static func validPack(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 1024 && id.trimmingCharacters(in: .whitespacesAndNewlines) == id &&
            id.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    static func validArchivePack(_ id: String) -> Bool {
        validPack(id) && id.utf8.count <= 1022 && !id.contains("/") && !id.contains("\\") && id != "." && id != ".."
    }

    var isValid: Bool {
        switch self {
        case .pack(let id, _): Self.validPack(id)
        case .archive(let id): Self.validArchivePack(id)
        case .move(let id, let anchor): AttachedSticker.validDigest(id) &&
            (anchor.map { $0 != id && AttachedSticker.validDigest($0) } ?? true)
        default: AttachedSticker.validDigest(id)
        }
    }

    func verified(by result: StickerLibraryResult) -> Bool {
        guard result.isValid else { return false }
        switch self {
        case .save(let id): return result.saved?.contains(id) == true
        case .remove(let id): return result.saved.map { !$0.contains(id) } == true
        case .move(let id, let anchor):
            guard let list = result.saved else { return false }
            if let anchor {
                guard let index = list.firstIndex(of: anchor), list.indices.contains(index + 1) else { return false }
                return list[index + 1] == id
            }
            return list.first == id
        case .archive: return false
        case .pack(let id, let added):
            guard result.addedFeed == true, result.complete == true, let packs = result.packs else { return false }
            return packs.contains(where: { $0.id == id }) == added
        }
    }
}

/// Journal pending mutations only; the canonical collection stays on the
/// service. An unknown result blocks a new mutation to that subject after
/// logout or restart, until a complete read confirms the intended state.
@MainActor
final class StickerLibraryJournal {
    struct Record: Codable, Equatable {
        let operation: String
        let edit: StickerLibraryEdit
    }

    struct Reviewed: Codable, Equatable {
        let edit: StickerLibraryEdit
        var outcome: StickerLibraryOutcome
    }

    private struct Document: Codable {
        let account: String
        let records: [Record]
        var reviewed: [String: Reviewed]? = nil
    }

    private let account: String
    private let disk: any InboxPersistence
    private let database: SQLiteInbox?
    private var persistedRows: [SQLiteInbox.LocalRecord] = []
    private(set) var records: [Record] = []
    private var reviewed: [String: Reviewed] = [:]

    init(account: String, disk: any InboxPersistence, database: SQLiteInbox? = nil) throws {
        self.account = account
        self.disk = disk
        self.database = database
        let rows = try database?.localRecords(account, .stickerActions)
        let document: Document?
        if let rows {
            var pending: [Record] = []
            var reviews: [String: Reviewed] = [:]
            let decoder = JSONDecoder()
            for row in rows {
                if row.key.hasPrefix("pending:") {
                    let record = try decoder.decode(Record.self, from: row.value)
                    guard "pending:" + record.operation == row.key else { throw StickerIssue.unsupported }
                    pending.append(record)
                } else if row.key.hasPrefix("review:") {
                    reviews[String(row.key.dropFirst(7))] = try decoder.decode(Reviewed.self, from: row.value)
                } else {
                    throw StickerIssue.unsupported
                }
            }
            document = .init(account: account, records: pending, reviewed: reviews)
        } else {
            document = try disk.load().map { try JSONDecoder().decode(Document.self, from: $0) }
        }
        if let saved = document {
            let receipts = saved.reviewed ?? [:]
            guard saved.account == account, saved.records.count <= 128, receipts.count <= 512,
                  Set(saved.records.map(\.edit.key)).count == saved.records.count,
                  Set(saved.records.map(\.operation)).count == saved.records.count,
                  saved.records.allSatisfy({ $0.edit.isValid && TextDelivery.protocolID(for: $0.operation) != 0 }),
                  receipts.allSatisfy({ key, value in
                      guard TextDelivery.protocolID(for: key) != 0, value.edit.isValid else { return false }
                      switch value.edit {
                      case .save, .remove, .move: return true
                      default: return false
                      }
                  }),
                  saved.records.allSatisfy({ row in receipts[row.operation].map {
                      $0.edit == row.edit && $0.outcome == .needsReview
                  } ?? true }),
                  receipts.values.filter({ $0.outcome == .needsReview }).count ==
                    saved.records.filter({ receipts[$0.operation] != nil }).count
            else { throw StickerIssue.unsupported }
            records = saved.records
            reviewed = receipts
        }
        if let database {
            if let rows {
                persistedRows = rows
            } else {
                let imported = try Self.sqlRows(records, reviewed: reviewed)
                guard try database.importLocalRecords(account, .stickerActions, rows: imported)
                else { throw InboxError.conflictingReplay }
                persistedRows = imported
            }
        }
    }

    func hasPending(_ edit: StickerLibraryEdit) -> Bool { records.contains { $0.edit.key == edit.key } }

    func reviewedReceipt(_ operation: String) -> Reviewed? { reviewed[operation] }

    func begin(_ edit: StickerLibraryEdit, reviewedOperation: String? = nil) throws -> Record {
        guard edit.isValid, records.count < 128, !hasPending(edit) else { throw StickerIssue.unsupported }
        let operation = reviewedOperation ?? UUID().uuidString.lowercased()
        guard TextDelivery.protocolID(for: operation) != 0, reviewed[operation] == nil,
              !records.contains(where: { $0.operation == operation }) else { throw StickerIssue.unsupported }
        let record = Record(operation: operation, edit: edit)
        var next = reviewed
        if reviewedOperation != nil {
            guard reviewed.count < 512 else { throw StickerIssue.unsupported }
            switch edit {
            case .save, .remove, .move: next[operation] = .init(edit: edit, outcome: .needsReview)
            default: throw StickerIssue.unsupported
            }
        }
        try commit(records + [record], reviewed: next)
        return record
    }

    func finish(_ entry: Record, with outcome: StickerLibraryOutcome, result: StickerLibraryResult? = nil) throws {
        guard records.contains(entry) else { return }
        switch outcome {
        case .needsReview: return
        case .accepted:
            guard let result, entry.edit.verified(by: result) else { return }
        case .notSubmitted, .rejected: break
        }
        var next = reviewed
        next[entry.operation]?.outcome = outcome
        try commit(records.filter { $0.operation != entry.operation }, reviewed: next)
    }

    func reconcile(_ result: StickerLibraryResult) throws {
        let retained = records.filter { !$0.edit.verified(by: result) }
        if retained.count != records.count {
            var next = reviewed
            for row in records where row.edit.verified(by: result) { next[row.operation]?.outcome = .accepted }
            try commit(retained, reviewed: next)
        }
    }

    func pendingArchive(_ pack: String) -> Record? { records.first { $0.edit == .archive(pack) } }

    func confirmedArchive(_ bundle: StickerPackBundle) throws -> Record? {
        guard bundle.account == account, bundle.status == .ready,
              let entry = pendingArchive(bundle.pack), entry.operation == bundle.operation else { return nil }
        try commit(records.filter { $0.operation != entry.operation }, reviewed: reviewed)
        return entry
    }

    private static func sqlRows(_ records: [Record], reviewed: [String: Reviewed]) throws -> [SQLiteInbox.LocalRecord] {
        let pending = try records.map { try SQLiteInbox.LocalRecord(key: "pending:" + $0.operation, record: $0) }
        let reviews = try reviewed.sorted(by: { $0.key < $1.key }).map {
            try SQLiteInbox.LocalRecord(key: "review:" + $0.key, record: $0.value)
        }
        return pending + reviews
    }

    private func commit(_ new: [Record], reviewed next: [String: Reviewed]) throws {
        if let database {
            let rows = try Self.sqlRows(new, reviewed: next)
            try database.changeLocalRecords(account, .stickerActions, from: persistedRows, to: rows)
            persistedRows = rows
        } else {
            let bytes = try JSONEncoder().encode(Document(account: account, records: new, reviewed: next.isEmpty ? nil : next))
            try disk.save(bytes)
        }
        records = new
        reviewed = next
    }
}
