import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Reads only the exported agent-wechat mirror, not another app's database.
enum ChatMirrorComparison {
    static let maximumBytes = 64 * 1024 * 1024
    static let maximumRows = 5_000
    static let maximumThreads = 16
    enum Issue: Error, Equatable { case file, schema, overLimit, invalidRow, noRows }

    struct MirrorRow: Sendable {
        let id: String
        let time: Int64
        let recalled: Bool
        let digest: SHA256.Digest?
        fileprivate let excerpt: String?
    }

    struct Slice: Sendable {
        let thread: String
        let rows: [MirrorRow]
        fileprivate init(thread: String, rows: [MirrorRow]) { self.thread = thread; self.rows = rows }
    }

    struct Batch: Sendable {
        let requested: Set<String>
        let slices: [String: Slice]
        var rowCount: Int { slices.values.reduce(0) { $0 + $1.rows.count } }
    }

    struct Window: Equatable, Sendable {
        let from: Int64
        let before: Int64

        init?(start: Date, through end: Date, calendar: Calendar = .current) {
            let first = calendar.startOfDay(for: start)
            let last = calendar.startOfDay(for: end)
            guard first <= last, let following = calendar.date(byAdding: .day, value: 1, to: last),
                  (0...Double(UInt32.max)).contains(first.timeIntervalSince1970),
                  (1...Double(UInt32.max) + 1).contains(following.timeIntervalSince1970) else { return nil }
            from = Int64(first.timeIntervalSince1970)
            before = Int64(following.timeIntervalSince1970)
        }

        fileprivate init(from: Int64, before: Int64) { self.from = from; self.before = before }
        fileprivate static let all = Self(from: 1, before: Int64(UInt32.max) + 1)
    }

    static let maximumExportBytes = 16 * 1024 * 1024

    struct ExportPlan: Identifiable, Sendable {
        let id = UUID()
        let threads: Set<String>
        let includesPlainText: Bool
        fileprivate let account: String
        fileprivate let rows: [ExportRow]

        var count: Int { rows.count }
        var textCount: Int { rows.lazy.filter { $0.body != nil }.count }
        var recallCount: Int { rows.lazy.filter(\.recalled).count }
        var threadCounts: [String: Int] {
            rows.reduce(into: [:]) { $0[$1.key.threadID, default: 0] += 1 }
        }
    }

    fileprivate struct ExportRow: Sendable {
        let key: MessageKey
        let time: Int64
        let recalled: Bool
        let body: String?
    }

    /// Snapshot one date range from the currently authorized phone inbox.
    /// Mirror files carry no account object, attachment descriptor or local task.
    static func prepareExport(thread: String, window: Window, includesPlainText: Bool,
                              store: DemoStore) throws -> ExportPlan {
        try prepareExport(threads: [thread], window: window, includesPlainText: includesPlainText, store: store)
    }

    static func prepareExport(threads: Set<String>, window: Window, includesPlainText: Bool,
                              store: DemoStore) throws -> ExportPlan {
        guard store.hasOpenLiveInbox, validThreads(threads), threads.allSatisfy(store.canReadLocalThread)
        else { throw Issue.invalidRow }
        var rows: [ExportRow] = []
        var evidenceBytes = 0
        var keys = Set<MessageKey>()
        for thread in threads.sorted() {
            for row in store.history(thread) where !row.isLocal && TextDelivery.validServerID(row.id) {
                guard let time = Int64(exactly: row.timestamp), (window.from..<window.before).contains(time), time > 0
                else { continue }
                guard rows.count < maximumRows else { throw Issue.overLimit }
                guard keys.insert(row.key).inserted else { throw Issue.invalidRow }
                let recalled = store.isRecalled(row.serviceKey)
                let body = includesPlainText && !recalled ? exportPlainText(row, store: store) : nil
                // Reserve room for page/header/record overhead before the SQLite
                // encoder is invoked; raw payloads are never copied here.
                evidenceBytes += (body?.utf8.count ?? 0) + thread.utf8.count + 160
                guard evidenceBytes <= maximumExportBytes / 2 else { throw Issue.overLimit }
                rows.append(.init(key: row.key, time: time, recalled: recalled, body: body))
            }
        }
        guard !rows.isEmpty else { throw Issue.noRows }
        return .init(threads: threads, includesPlainText: includesPlainText, account: store.snapshot.account, rows: rows)
    }

    private static func exportPlainText(_ row: ChatMessage, store: DemoStore) -> String? {
        guard let body = localPlainText(row, store: store), (1...16384).contains(body.utf8.count),
              !body.utf8.contains(0), !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return body
    }

    static func remainsExportable(_ plan: ExportPlan, store: DemoStore) -> Bool {
        guard store.hasOpenLiveInbox, store.snapshot.account == plan.account,
              plan.threads.allSatisfy(store.canReadLocalThread) else { return false }
        let keys = Set(plan.rows.map(\.key))
        let stored = Dictionary(store.snapshot.messages.lazy.filter { keys.contains($0.key) && !$0.isLocal }
            .map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        return plan.rows.allSatisfy { selected in
            guard let row = stored[selected.key], Int64(exactly: row.timestamp) == selected.time,
                  store.isRecalled(row.serviceKey) == selected.recalled else { return false }
            return selected.body.map { exportPlainText(row, store: store) == $0 } ?? true
        }
    }

    static func encodeExport(_ plan: ExportPlan) throws -> Data {
        try Task.checkCancellation()
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(":memory:", &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { if let opened { sqlite3_close(opened) } }
        guard status == SQLITE_OK, let db = opened,
              sqlite3_exec(db, """
                CREATE TABLE native_messages (
                  thread_id TEXT NOT NULL, server_id TEXT NOT NULL, created_at INTEGER NOT NULL,
                  is_recalled INTEGER NOT NULL, message_type INTEGER NOT NULL, body TEXT,
                  PRIMARY KEY (thread_id, server_id)
                ) WITHOUT ROWID;
                BEGIN IMMEDIATE;
                """, nil, nil, nil) == SQLITE_OK else { throw Issue.schema }
        try withStatement(db, """
            INSERT INTO native_messages (thread_id,server_id,created_at,is_recalled,message_type,body)
            VALUES (?1,?2,?3,?4,?5,?6)
            """) { query in
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for row in plan.rows {
                try Task.checkCancellation()
                guard sqlite3_bind_text(query, 1, row.key.threadID, -1, copy) == SQLITE_OK,
                      sqlite3_bind_text(query, 2, row.key.serverOrLocalID, -1, copy) == SQLITE_OK,
                      sqlite3_bind_int64(query, 3, row.time) == SQLITE_OK,
                      sqlite3_bind_int(query, 4, row.recalled ? 1 : 0) == SQLITE_OK,
                      sqlite3_bind_int(query, 5, row.body == nil ? 0 : 1) == SQLITE_OK
                else { throw Issue.schema }
                let body = row.body.map { sqlite3_bind_text(query, 6, $0, -1, copy) } ?? sqlite3_bind_null(query, 6)
                guard body == SQLITE_OK, sqlite3_step(query) == SQLITE_DONE, sqlite3_reset(query) == SQLITE_OK
                else { throw Issue.schema }
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw Issue.schema }
        var count: Int64 = 0
        guard let bytes = sqlite3_serialize(db, "main", &count, 0) else { throw Issue.file }
        defer { sqlite3_free(bytes) }
        guard (100...Int64(maximumExportBytes)).contains(count) else { throw Issue.overLimit }
        try Task.checkCancellation()
        return .init(bytes: bytes, count: Int(count))
    }

    enum Difference: String, CaseIterable, Identifiable {
        case mirrorOnly, phoneOnly, different, sameText, seenBoth, recalled, recallDifference
        var id: Self { self }
        var title: String {
            switch self {
            case .mirrorOnly: "仅镜像"
            case .phoneOnly: "仅本机"
            case .different: "文字不同"
            case .sameText: "文字一致"
            case .seenBoth: "两边都有 · 内容未比"
            case .recalled: "已撤回"
            case .recallDifference: "撤回状态不同"
            }
        }
        var symbol: String {
            switch self {
            case .mirrorOnly: "externaldrive"
            case .phoneOnly: "iphone"
            case .different: "exclamationmark.circle"
            case .sameText: "checkmark.circle"
            case .seenBoth: "circle.lefthalf.filled"
            case .recalled, .recallDifference: "arrow.uturn.backward"
            }
        }
    }

    struct Finding: Identifiable {
        let id: String
        let date: Date
        let difference: Difference
        let origin: MessageKey?
    }

    struct Result {
        let findings: [Finding]
        let first: Date
        let last: Date
    }

    private final class Budget {
        var steps = 1_000
    }

    static func read(_ url: URL, thread: String, window: Window? = nil) throws -> Slice {
        let batch = try readBatch(url, threads: [thread], window: window)
        guard let slice = batch.slices[thread] else { throw Issue.noRows }
        return slice
    }

    /// Copies a bounded regular file into one buffer. SQLite cannot open the
    /// source path, WAL or a second database. One query admits only exact IDs.
    static func readBatch(_ url: URL, threads: Set<String>, window: Window? = nil) throws -> Batch {
        guard url.isFileURL, validThreads(threads) else { throw Issue.file }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw Issue.file }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 100 else { throw Issue.file }
        guard before.st_size <= maximumBytes else { throw Issue.overLimit }
        let length = Int(before.st_size)
        var data = Data()
        data.reserveCapacity(length)
        while data.count < length {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: min(length - data.count, 256 * 1024)), !chunk.isEmpty else {
                throw Issue.file
            }
            data.append(chunk)
        }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw Issue.file }
        return try readBatch(&data, threads: threads, window: window)
    }

    private static func validThreads(_ threads: Set<String>) -> Bool {
        (1...maximumThreads).contains(threads.count) && threads.allSatisfy(DirectoryCache.validID)
    }

    static func read(_ data: inout Data, thread: String, window: Window? = nil) throws -> Slice {
        let batch = try readBatch(&data, threads: [thread], window: window)
        guard let slice = batch.slices[thread] else { throw Issue.noRows }
        return slice
    }

    static func readBatch(_ data: inout Data, threads: Set<String>, window: Window? = nil) throws -> Batch {
        guard data.count >= 100, data.count <= maximumBytes, validThreads(threads),
              data.prefix(16).elementsEqual("SQLite format 3\0".utf8),
              data[data.startIndex + 18] == 1, data[data.startIndex + 19] == 1 else { throw Issue.file }
        let length = Int64(data.count)
        return try data.withUnsafeMutableBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { throw Issue.file }
            var opened: OpaquePointer?
            let status = sqlite3_open_v2(":memory:", &opened,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_PRIVATECACHE, nil)
            defer { if let opened { sqlite3_close(opened) } }
            guard status == SQLITE_OK, let db = opened,
                  sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY",
                               nil, nil, nil) == SQLITE_OK,
                  sqlite3_deserialize(db, "main", bytes, length, length, UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK
            else { throw Issue.schema }
            let budget = Budget()
            sqlite3_progress_handler(db, 2_000, { pointer in
                guard let pointer else { return 1 }
                let state = Unmanaged<Budget>.fromOpaque(pointer).takeUnretainedValue()
                state.steps -= 1
                return state.steps < 0 || Task.isCancelled ? 1 : 0
            }, Unmanaged.passUnretained(budget).toOpaque())
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            guard sqlite3_set_authorizer(db, { _, action, first, second, schema, _ in
                switch action {
                case SQLITE_SELECT: return SQLITE_OK
                case SQLITE_READ:
                    guard let first, let schema, String(cString: schema) == "main" else { return SQLITE_DENY }
                    let table = String(cString: first)
                    return ["sqlite_master", "sqlite_schema", "native_messages"].contains(table) ? SQLITE_OK : SQLITE_DENY
                case SQLITE_FUNCTION:
                    return second.map { String(cString: $0) } == "length" ? SQLITE_OK : SQLITE_DENY
                default: return SQLITE_DENY
                }
            }, nil) == SQLITE_OK else { throw Issue.schema }
            try withStatement(db, "SELECT sql FROM main.sqlite_schema WHERE type='table' AND name='native_messages'") { query in
                guard sqlite3_step(query) == SQLITE_ROW, let sql = text(query, 0, limit: 8192),
                      sql.uppercased().hasPrefix("CREATE TABLE"),
                      sqlite3_step(query) == SQLITE_DONE else { throw Issue.schema }
            }
            // Only the number of placeholders is generated. Every ID and
            // date is bound, including IDs not present in the snapshot.
            let ids = threads.sorted()
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            return try withStatement(db, """
                SELECT thread_id, server_id, created_at, is_recalled,
                  CASE WHEN message_type=1 AND is_recalled=0
                    AND length(CAST(body AS BLOB)) BETWEEN 1 AND 16384 THEN body ELSE NULL END
                FROM main.native_messages
                WHERE thread_id COLLATE BINARY IN (\(placeholders)) AND created_at >= ? AND created_at < ?
                LIMIT ?
                """) { query in
                let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (index, id) in ids.enumerated() {
                    guard sqlite3_bind_text(query, Int32(index + 1), id, -1, copy) == SQLITE_OK
                    else { throw Issue.schema }
                }
                let interval = window ?? .all
                let first = Int32(ids.count + 1)
                guard sqlite3_bind_int64(query, first, interval.from) == SQLITE_OK,
                      sqlite3_bind_int64(query, first + 1, interval.before) == SQLITE_OK,
                      sqlite3_bind_int(query, first + 2, Int32(maximumRows + 1)) == SQLITE_OK else { throw Issue.schema }
                var grouped: [String: [MirrorRow]] = [:]
                var seen = Set<MessageKey>()
                while true {
                    try Task.checkCancellation()
                    switch sqlite3_step(query) {
                    case SQLITE_DONE:
                        let slices = Dictionary(uniqueKeysWithValues: grouped.map { (thread, rows) in
                            (thread, Slice(thread: thread, rows: rows))
                        })
                        return Batch(requested: threads, slices: slices)
                    case SQLITE_INTERRUPT: throw Issue.overLimit
                    case SQLITE_ROW: break
                    default: throw Issue.schema
                    }
                    guard seen.count < maximumRows else { throw Issue.overLimit }
                    guard let thread = text(query, 0, limit: 512), threads.contains(thread),
                          let id = text(query, 1, limit: 20), TextDelivery.validServerID(id),
                          seen.insert(.init(threadID: thread, serverOrLocalID: id)).inserted,
                          sqlite3_column_type(query, 2) == SQLITE_INTEGER,
                          sqlite3_column_type(query, 3) == SQLITE_INTEGER else { throw Issue.invalidRow }
                    let timestamp = sqlite3_column_int64(query, 2), flag = sqlite3_column_int64(query, 3)
                    guard (1...Int64(UInt32.max)).contains(timestamp), (interval.from..<interval.before).contains(timestamp),
                          flag == 0 || flag == 1 else { throw Issue.invalidRow }
                    let body = flag == 0 ? text(query, 4, limit: 16_384) : nil
                    grouped[thread, default: []].append(
                        .init(id: id, time: timestamp, recalled: flag == 1, digest: body.flatMap(digest),
                              excerpt: body.flatMap(preview))
                    )
                }
            }
        }
    }

    private static func withStatement<T>(_ db: OpaquePointer, _ sql: String,
                                         read: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        defer { if let query { sqlite3_finalize(query) } }
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw Issue.schema }
        return try read(query)
    }

    private static func text(_ query: OpaquePointer, _ column: Int32, limit: Int) -> String? {
        guard sqlite3_column_type(query, column) == SQLITE_TEXT else { return nil }
        let length = Int(sqlite3_column_bytes(query, column))
        guard (1...limit).contains(length), let value = sqlite3_column_text(query, column) else { return nil }
        return String(bytes: UnsafeBufferPointer(start: value, count: length), encoding: .utf8)
    }

    private static func digest(_ input: String) -> SHA256.Digest? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.utf8.contains(0) else { return nil }
        return SHA256.hash(data: Data(value.utf8))
    }

    static func compare(_ slice: Slice, thread: String, store: DemoStore) -> Result? {
        let mirror = slice.rows
        guard slice.thread == thread, store.hasOpenLiveInbox, store.canReadLocalThread(thread),
              let first = mirror.map(\.time).min(), let last = mirror.map(\.time).max() else { return nil }
        let nativeIDs = Set(mirror.map(\.id))
        let local = store.history(thread).filter { !$0.isLocal && TextDelivery.validServerID($0.id) }
        let byID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        var results = mirror.map { item -> Finding in
            let key = MessageKey(threadID: thread, serverOrLocalID: item.id)
            let row = byID[item.id]
            let removed = store.isRecalled(key)
            let kind: Difference
            if item.recalled || removed {
                kind = item.recalled == removed || row == nil ? .recalled : .recallDifference
            } else if let row {
                if let native = item.digest, let phone = localTextDigest(row, store: store) {
                    kind = native == phone ? .sameText : .different
                } else { kind = .seenBoth }
            } else { kind = .mirrorOnly }
            // Never reveal an original behind an imported or local recall.
            return .init(id: item.id, date: Date(timeIntervalSince1970: TimeInterval(item.time)), difference: kind,
                         origin: row != nil && !item.recalled && !removed ? key : nil)
        }
        results += local.compactMap { row in
            guard !nativeIDs.contains(row.id), (Double(first)...Double(last)).contains(row.timestamp) else { return nil }
            let recalled = store.isRecalled(row.serviceKey)
            return .init(id: row.id, date: row.date, difference: recalled ? .recalled : .phoneOnly,
                         origin: recalled ? nil : row.key)
        }
        return .init(findings: results.sorted { ($0.date, $0.id) > ($1.date, $1.id) },
                     first: Date(timeIntervalSince1970: TimeInterval(first)),
                     last: Date(timeIntervalSince1970: TimeInterval(last)))
    }

    struct TimelineEntry: Identifiable {
        let finding: Finding
        let phone: String?
        let mirror: String?
        let sameText: Bool
        let hidesRecalledContent: Bool
        var id: String { finding.id }
    }

    struct TimelineDay: Identifiable {
        let date: Date
        fileprivate(set) var entries: [TimelineEntry]
        var id: Date { date }
    }

    struct TimelinePage {
        static let size = 40
        let index: Int
        let total: Int
        let days: [TimelineDay]
    }

    /// Present a chronological page from the newest-first comparison. Only
    /// this page's excerpts are prepared, using the current inbox/recall state.
    static func timelinePage(_ findings: [Finding], index: Int, slice: Slice, thread: String,
                             store: DemoStore, calendar: Calendar = .current) -> TimelinePage? {
        guard !findings.isEmpty, slice.thread == thread, store.hasOpenLiveInbox,
              store.canReadLocalThread(thread) else { return nil }
        let total = (findings.count - 1) / TimelinePage.size + 1
        let page = min(max(index, 0), total - 1)
        let selected = findings.dropFirst(page * TimelinePage.size).prefix(TimelinePage.size).reversed()
        let ids = Set(selected.map(\.id))
        let mirror = Dictionary(uniqueKeysWithValues: slice.rows.lazy.filter { ids.contains($0.id) }.map { ($0.id, $0) })
        let local = Dictionary(store.history(thread).lazy.filter { ids.contains($0.id) && !$0.isLocal }.map { ($0.id, $0) },
                               uniquingKeysWith: { original, _ in original })
        var days: [TimelineDay] = []
        for finding in selected {
            let item = mirror[finding.id]
            let row = local[finding.id]
            guard item != nil || row != nil else { continue }
            let key = MessageKey(threadID: thread, serverOrLocalID: finding.id)
            let hide = item?.recalled == true || store.isRecalled(key)
            let phone = hide ? nil : row.flatMap { localPlainText($0, store: store) }.flatMap(preview)
            let copy = hide ? nil : item?.excerpt
            let entry = TimelineEntry(finding: finding, phone: phone, mirror: copy,
                                      sameText: finding.difference == .sameText && phone != nil && phone == copy,
                                      hidesRecalledContent: hide)
            let date = calendar.startOfDay(for: finding.date)
            if days.last?.date == date {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(.init(date: date, entries: [entry]))
            }
        }
        return .init(index: page, total: total, days: days)
    }

    struct Detail {
        let phone: String?
        let mirror: String?
        let canOpenPhone: Bool
        let hidesRecalledContent: Bool
    }

    static func detail(_ id: String, slice: Slice, thread: String, store: DemoStore) -> Detail? {
        guard slice.thread == thread, store.hasOpenLiveInbox, store.canReadLocalThread(thread),
              TextDelivery.validServerID(id) else { return nil }
        let item = slice.rows.first { $0.id == id }
        let key = MessageKey(threadID: thread, serverOrLocalID: id)
        let row = store.localReadMessage(key, thread: thread)
        if item == nil {
            guard let row, let first = slice.rows.map(\.time).min(), let last = slice.rows.map(\.time).max(),
                  (Double(first)...Double(last)).contains(row.timestamp) else { return nil }
        }
        if item?.recalled == true || store.isRecalled(key) {
            return .init(phone: nil, mirror: nil, canOpenPhone: false, hidesRecalledContent: true)
        }
        guard item != nil || row != nil else { return nil }
        return .init(phone: row.flatMap { localPlainText($0, store: store) }.flatMap(preview),
                     mirror: item?.excerpt, canOpenPhone: row != nil, hidesRecalledContent: false)
    }

    private static func preview(_ text: String) -> String? {
        let clean = String(String.UnicodeScalarView(text.unicodeScalars.prefix(513).filter {
            let value = $0.value
            return ($0.properties.generalCategory != .control || [9, 10, 13].contains(value)) &&
                ![0x061C, 0x200E, 0x200F].contains(value) &&
                !(0x202A...0x202E).contains(value) && !(0x2066...0x2069).contains(value)
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return String(clean.prefix(512)) + (text.unicodeScalars.dropFirst(512).isEmpty ? "" : "…")
    }

    private static func localTextDigest(_ row: ChatMessage, store: DemoStore) -> SHA256.Digest? {
        localPlainText(row, store: store).flatMap(digest)
    }

    private static func localPlainText(_ row: ChatMessage, store: DemoStore) -> String? {
        guard !row.isSystemNotice, row.callHistory == nil, row.quoteServerID == nil, !row.hasStaticCard,
              row.attachedImage == nil, row.attachedVideo == nil, row.attachedFile == nil, row.attachedVoice == nil,
              row.attachedSticker == nil, row.attachedLink == nil, row.attachedForward == nil else { return nil }
        if let sender = row.groupSenderID, row.body.hasPrefix(sender + ":\n"), store.verifiedSender(row) == nil {
            return nil
        }
        return store.displayBody(row)
    }
}

#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct ChatMirrorComparisonPanel<Destination: View>: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace
    var sharedSlice: (() -> ChatMirrorComparison.Slice?)? = nil
    @ViewBuilder let destination: (MessageKey) -> Destination
    @Environment(\.scenePhase) private var scene
    @State private var confirm = false
    @State private var choose = false
    @State private var imported: ChatMirrorComparison.Slice?
    @State private var importedLease: UUID?
    @State private var timelineMode = false
    @State private var timelinePage = 0
    @State private var useDates = false
    @State private var firstDay = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var lastDay = Date.now
    @State private var requestedWindow: ChatMirrorComparison.Window?
    @State private var pickerLease: UUID?
    @State private var filter: ChatMirrorComparison.Difference?
    @State private var limit = 40
    @State private var reading: Task<Void, Never>?
    @State private var request: UUID?
    @State private var error: String?

    private var lease: UUID? {
        guard UIApplication.shared.isProtectedDataAvailable, store.canReadLocalThread(chat.id) else { return nil }
        return workspace.connectedInboxLease(store: store)
    }
    private var available: Bool { scene == .active && lease != nil && (sharedSlice == nil || currentSlice != nil) }
    private var currentSlice: ChatMirrorComparison.Slice? {
        if let sharedSlice { return sharedSlice() }
        guard let importedLease, importedLease == lease else { return nil }
        return imported
    }
    private var window: ChatMirrorComparison.Window? {
        useDates ? .init(start: firstDay, through: lastDay) : nil
    }

    var body: some View {
        Group {
            if available {
                List {
                    Section {
                        LabeledContent("会话", value: store.currentTitle(chat))
                        if sharedSlice == nil {
                            Toggle("按日期对比", isOn: $useDates).disabled(reading != nil)
                            if useDates {
                                DatePicker("开始日期", selection: $firstDay, displayedComponents: .date)
                                DatePicker("结束日期", selection: $lastDay, displayedComponents: .date)
                            }
                            Button { confirm = true } label: {
                                Label(imported == nil ? "选取镜像副本" : "更换镜像副本", systemImage: "doc.badge.plus")
                            }
                            .disabled(reading != nil || (useDates && window == nil))
                            if reading != nil { ProgressView("正在读取所选会话…") }
                            if let error { Text(verbatim: error).foregroundStyle(.secondary) }
                        }
                    } footer: {
                        if sharedSlice == nil {
                            Text("只读取所选副本的当前会话。较长的会话可以分日期对比，每段最多 5,000 条；文件和本机聊天均不会修改。")
                        } else {
                            Text("只读视图。会话与同一份副本的其他对比结果一起清除。")
                        }
                    }
                    if let slice = currentSlice, let result = ChatMirrorComparison.compare(slice, thread: chat.id, store: store) {
                        report(result, slice: slice)
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("会话不可对比", systemImage: "lock",
                                       description: Text("请在前台连接当前账号。"))
            }
        }
        .navigationTitle("镜像对比")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("对比本机和镜像？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认账号并选取文件") {
                guard available, let lease, !useDates || window != nil else { return }
                requestedWindow = window
                pickerLease = lease
                choose = true
            }
        } message: {
            Text("请确认副本属于当前微信账号 \(workspace.account)。副本不包含可验证的账号标识；此操作只读，不会合并两边的记录。")
        }
        .fileImporter(isPresented: $choose, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result, scene != .background, let lease, lease == pickerLease {
                load(url, window: requestedWindow, lease: lease)
            }
            requestedWindow = nil
            pickerLease = nil
        }
        .onChange(of: filter) { limit = 40; timelinePage = 0 }
        .onChange(of: lease) { clear() }
        .onChange(of: scene) { if scene == .background { clear() } }
        .onDisappear { if scene == .background || lease == nil { clear() } }
    }

    @ViewBuilder
    private func report(_ result: ChatMirrorComparison.Result, slice: ChatMirrorComparison.Slice) -> some View {
        let counts = Dictionary(grouping: result.findings, by: \.difference).mapValues(\.count)
        let rows = result.findings.filter { filter == nil || $0.difference == filter }
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("镜像覆盖时间").font(.subheadline.weight(.semibold))
                Text(result.first, format: .dateTime.year().month().day().hour().minute())
                Text(result.last, format: .dateTime.year().month().day().hour().minute())
            }
            .font(.footnote)
            Picker("浏览方式", selection: $timelineMode) {
                Text("差异列表").tag(false)
                Text("时间线").tag(true)
            }
            .pickerStyle(.segmented)
            Picker("查看差异", selection: $filter) {
                Text("全部（\(result.findings.count)）").tag(nil as ChatMirrorComparison.Difference?)
                ForEach(ChatMirrorComparison.Difference.allCases) { kind in
                    Text("\(kind.title)（\(counts[kind, default: 0])）").tag(Optional(kind))
                }
            }
            if sharedSlice == nil { Button("清除本次对比", role: .destructive, action: clear) }
        } footer: {
            Text("只在镜像覆盖时间内判断「仅本机」。图片等非纯文本只核对消息是否存在，不比较内容。缺失不代表对方删除了消息。")
        }
        if timelineMode, let page = ChatMirrorComparison.timelinePage(
            rows, index: timelinePage, slice: slice, thread: chat.id, store: store
        ) {
            timeline(page)
        } else {
            Section("对比结果") {
                if rows.isEmpty { Text("此类没有记录").foregroundStyle(.secondary) }
                ForEach(rows.prefix(limit)) { finding in
                    if finding.difference != .recalled && finding.difference != .recallDifference {
                        NavigationLink {
                            detail(finding)
                        } label: { row(finding) }
                    } else {
                        row(finding)
                    }
                }
                if rows.count > limit { Button("显示更多记录") { limit += 40 } }
            }
        }
    }

    @ViewBuilder
    private func timeline(_ page: ChatMirrorComparison.TimelinePage) -> some View {
        Section {
            if page.total > 1 {
                LabeledContent("时间线页码", value: "\(page.index + 1) / \(page.total)")
                ViewThatFits(in: .horizontal) {
                    HStack { earlier(in: page); Spacer(); later(in: page) }
                    VStack(alignment: .leading) { earlier(in: page); later(in: page) }
                }
                .buttonStyle(.borderless)
            } else {
                LabeledContent("排列顺序", value: "较早 → 较新")
            }
        } footer: {
            Text("从上到下按时间阅读。「仅镜像」不会加入本机聊天，也不能转发或回复。")
        }
        ForEach(page.days) { day in
            Section {
                ForEach(day.entries) { entry in
                    if !entry.hidesRecalledContent && (entry.finding.origin != nil || entry.mirror != nil) {
                        NavigationLink { detail(entry.finding) } label: { timelineRow(entry) }
                    } else {
                        timelineRow(entry)
                    }
                }
            } header: {
                Text(day.date, format: .dateTime.year().month().day().weekday())
            }
        }
    }

    private func earlier(in page: ChatMirrorComparison.TimelinePage) -> some View {
        Button { timelinePage = page.index + 1 } label: {
            Label("更早", systemImage: "arrow.up").frame(minHeight: 44)
        }
        .disabled(page.index + 1 >= page.total)
    }

    private func later(in page: ChatMirrorComparison.TimelinePage) -> some View {
        Button { timelinePage = page.index - 1 } label: {
            Label("更晚", systemImage: "arrow.down").frame(minHeight: 44)
        }
        .disabled(page.index == 0)
    }

    private func timelineRow(_ entry: ChatMirrorComparison.TimelineEntry) -> some View {
        let kind = entry.finding.difference
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { timelineBadge(kind); Spacer(); time(entry) }
                VStack(alignment: .leading, spacing: 4) { timelineBadge(kind); time(entry) }
            }
            if entry.sameText, let body = entry.phone {
                excerpt(body, source: "两边", tint: AppPalette.accent)
            } else {
                if let phone = entry.phone { excerpt(phone, source: "本机", tint: AppPalette.accent) }
                if let mirror = entry.mirror { excerpt(mirror, source: "镜像", tint: .indigo) }
            }
        }
        .padding(.vertical, 6)
        .frame(minHeight: 44)
    }

    private func timelineBadge(_ kind: ChatMirrorComparison.Difference) -> some View {
        Label(kind.title, systemImage: kind.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(kind == .mirrorOnly ? Color.indigo : AppPalette.accent)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func time(_ entry: ChatMirrorComparison.TimelineEntry) -> some View {
        Text(entry.finding.date, format: .dateTime.hour().minute())
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .fixedSize()
    }

    private func excerpt(_ body: String, source: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: body).font(.subheadline).foregroundStyle(.primary).lineLimit(5)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func row(_ finding: ChatMirrorComparison.Finding) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(finding.difference.title).font(.subheadline.weight(.medium))
                Text(finding.date, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: finding.difference.symbol).foregroundStyle(.tint)
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func detail(_ finding: ChatMirrorComparison.Finding) -> some View {
        Group {
            if available, let slice = currentSlice,
               let detail = ChatMirrorComparison.detail(finding.id, slice: slice, thread: chat.id, store: store),
               !detail.hidesRecalledContent {
                List {
                    Section("本机") {
                        if let body = detail.phone { Text(verbatim: body) }
                        else { Text("没有可比较的纯文本").foregroundStyle(.secondary) }
                    }
                    Section("镜像副本") {
                        if let body = detail.mirror { Text(verbatim: body) }
                        else { Text("没有可比较的纯文本").foregroundStyle(.secondary) }
                    }
                    if detail.canOpenPhone, let key = finding.origin {
                        NavigationLink {
                            if available, let current = currentSlice,
                               ChatMirrorComparison.detail(finding.id, slice: current, thread: chat.id, store: store)?.canOpenPhone == true {
                                destination(key)
                            } else {
                                ContentUnavailableView("原消息已不可查看", systemImage: "lock")
                            }
                        } label: { Label("定位本机原消息", systemImage: "scope") }
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("记录已不可查看", systemImage: "lock",
                                       description: Text("撤回后不会显示两边的原文。"))
            }
        }
        .navigationTitle("核对消息")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load(_ url: URL, window: ChatMirrorComparison.Window?, lease: UUID) {
        clear()
        let id = UUID(), thread = chat.id
        request = id
        reading = Task {
            let reader = Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try ChatMirrorComparison.read(url, thread: thread, window: window)
            }
            defer { if request == id { reading = nil; request = nil } }
            do {
                let rows = try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
                guard !Task.isCancelled, request == id, scene != .background, self.lease == lease else { return }
                imported = rows
                importedLease = lease
            } catch {
                guard !Task.isCancelled, request == id, scene != .background, self.lease == lease else { return }
                switch error as? ChatMirrorComparison.Issue {
                case .overLimit: self.error = "文件超过上限，或选定范围超过 5,000 条。可缩小日期范围后重试。"
                case .noRows: self.error = "此会话在所选范围内没有镜像记录。请核对账号、时间和文件。"
                default: self.error = "不是可读取的镜像副本。请使用独立的 SQLite 快照，不要直接选取正在同步的数据库。"
                }
            }
        }
    }

    private func clear() {
        request = nil
        reading?.cancel()
        reading = nil
        imported = nil
        importedLease = nil
        pickerLease = nil
        requestedWindow = nil
        filter = nil
        timelinePage = 0
        limit = 40
        error = nil
    }
}
/// Compare one Files snapshot across an explicitly reviewed set of chats.
@MainActor
struct ChatMirrorOverviewPanel<Destination: View>: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination

    private struct Review {
        let lease: UUID
        let threads: Set<String>
        let window: ChatMirrorComparison.Window
    }

    @Environment(\.scenePhase) private var scene
    @State private var threads: Set<String> = []
    @State private var start = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var end = Date.now
    @State private var confirming = false
    @State private var choosing = false
    @State private var review: Review?
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var batch: ChatMirrorComparison.Batch?
    @State private var batchLease: UUID?
    @State private var message: String?

    private var lease: UUID? {
        guard UIApplication.shared.isProtectedDataAvailable else { return nil }
        return workspace.connectedInboxLease(store: store)
    }
    private var available: Bool { lease != nil && scene == .active }
    private var window: ChatMirrorComparison.Window? { .init(start: start, through: end) }
    private var current: ChatMirrorComparison.Batch? {
        guard let batchLease, batchLease == lease, available else { return nil }
        return batch
    }

    var body: some View {
        Group {
            if available {
                Form {
                    Section {
                        NavigationLink {
                            LocalConversationScopePicker(title: "对比会话", store: store, workspace: workspace,
                                                         picks: $threads, maximum: ChatMirrorComparison.maximumThreads)
                        } label: {
                            LabeledContent("会话", value: threads.isEmpty ? "未选择" : "\(threads.count) 个")
                        }
                        DatePicker("开始日期", selection: $start, displayedComponents: .date)
                        DatePicker("结束日期", selection: $end, displayedComponents: .date)
                        Button {
                            guard let lease, let window, !threads.isEmpty,
                                  threads.allSatisfy(store.canReadLocalThread) else { return }
                            review = .init(lease: lease, threads: threads, window: window)
                            confirming = true
                        } label: {
                            Label(current == nil ? "选取镜像副本" : "更换镜像副本", systemImage: "doc.badge.plus")
                        }
                        .disabled(threads.isEmpty || window == nil)
                    } header: {
                        Text("选择范围")
                    } footer: {
                        Text("一次最多 16 个会话、共 5,000 条镜像记录。只读所选会话，不会导入或修改聊天。")
                    }
                    .disabled(task != nil)
                    if task != nil { ProgressView("正在读取所选会话…") }
                    if let message { Text(verbatim: message).font(.footnote).foregroundStyle(.secondary) }
                    if let comparison = current { overview(comparison) }
                }
            } else {
                ContentUnavailableView("镜像对比不可用", systemImage: "lock", description: Text("请在前台连接当前账号。"))
            }
        }
        .navigationTitle("多会话镜像对比")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("确认副本属于当前账号？", isPresented: $confirming, titleVisibility: .visible) {
            Button("确认账号并选取文件") {
                guard let review, review.lease == lease, available else { return }
                choosing = true
            }
            Button("取消", role: .cancel) { review = nil }
        } message: {
            Text("副本没有可验证的账号标识。请确认它属于 \(workspace.account)，并只读取刚才选择的 \(review?.threads.count ?? 0) 个会话。")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            defer { review = nil }
            guard case .success(let url) = result, let review, eligible(review) else { return }
            load(url, review: review)
        }
        .onChange(of: lease) { clear() }
        .onChange(of: scene) { if scene == .background { clear() } }
        .onChange(of: threads) { clear() }
        .onChange(of: start) { clear() }
        .onChange(of: end) { clear() }
        .onDisappear { if scene == .background || lease == nil { clear() } }
    }

    private func eligible(_ review: Review) -> Bool {
        scene != .background && review.lease == lease && review.window == window &&
            review.threads == threads && threads.allSatisfy(store.canReadLocalThread)
    }

    @ViewBuilder
    private func overview(_ comparison: ChatMirrorComparison.Batch) -> some View {
        let visible = store.localArchiveThreads().filter { comparison.requested.contains($0.id) && store.canReadLocalThread($0.id) }
        let count = visible.reduce(0) { $0 + (comparison.slices[$1.id]?.rows.count ?? 0) }
        Section {
            LabeledContent("读取到的镜像记录", value: "\(count) 条")
            Button("清除本次对比", role: .destructive, action: clear)
        }
        Section("会话结果") {
            ForEach(visible) { chat in
                if let slice = comparison.slices[chat.id],
                   let result = ChatMirrorComparison.compare(slice, thread: chat.id, store: store) {
                    NavigationLink {
                        ChatMirrorComparisonPanel(chat: chat, store: store, workspace: workspace,
                                                  sharedSlice: { current?.slices[chat.id] }) { key in
                            destination(chat, key)
                        }
                    } label: {
                        comparisonRow(chat, result: result)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: store.currentTitle(chat))
                        Text("副本在此日期范围内没有记录").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private func comparisonRow(_ chat: Chat, result: ChatMirrorComparison.Result) -> some View {
        let count = Dictionary(grouping: result.findings, by: \.difference).mapValues(\.count)
        let changed = count[.different, default: 0] + count[.recallDifference, default: 0]
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: store.currentTitle(chat)).font(.subheadline.weight(.semibold))
            Text("仅镜像 \(count[.mirrorOnly, default: 0]) · 仅本机 \(count[.phoneOnly, default: 0]) · 内容或撤回不同 \(changed)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func load(_ url: URL, review: Review) {
        clear()
        let id = UUID()
        generation = id
        task = Task {
            let worker = Task.detached(priority: .userInitiated) {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return try ChatMirrorComparison.readBatch(url, threads: review.threads, window: review.window)
            }
            defer { if generation == id { task = nil } }
            do {
                let comparison = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, generation == id, eligible(review) else { return }
                batch = comparison
                batchLease = review.lease
            } catch {
                guard !Task.isCancelled, generation == id, eligible(review) else { return }
                if error as? ChatMirrorComparison.Issue == .overLimit {
                    message = "文件或所选记录超过上限。请减少会话或缩短日期。"
                } else {
                    message = "无法读取此副本。请选取独立的 SQLite 镜像，不要选用正在同步的数据库。"
                }
            }
        }
    }

    private func clear() {
        generation = UUID()
        task?.cancel()
        task = nil
        review = nil
        batch = nil
        batchLease = nil
        message = nil
        confirming = false
    }
}

@MainActor
struct ChatMirrorExportPanel: View {
    let chat: Chat?
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var start = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var end = Date.now
    @State private var includeText = false
    @State private var threads: Set<String> = []
    @State private var plan: ChatMirrorComparison.ExportPlan?
    @State private var reviewedLease: UUID?
    @State private var preparing: Task<Void, Never>?
    @State private var export: VerifiedStagedCopy?
    @State private var ticket: UUID?
    @State private var status: String?

    private var lease: UUID? {
        guard scene != .background, UIApplication.shared.isProtectedDataAvailable else { return nil }
        return workspace.connectedInboxLease(store: store)
    }
    private var selected: Set<String> { chat.map { [$0.id] } ?? threads }
    private var scopeAllowed: Bool { selected.allSatisfy(store.canReadLocalThread) }
    private var bound: Bool { lease != nil && (chat == nil || scopeAllowed) }
    private var active: Bool { scene == .active && bound }
    private var window: ChatMirrorComparison.Window? { .init(start: start, through: end) }

    var body: some View {
        Group {
            if bound {
                Form {
                    Section {
                        if let chat {
                            LabeledContent("会话", value: store.currentTitle(chat))
                        } else {
                            NavigationLink {
                                LocalConversationScopePicker(title: "导出会话", store: store, workspace: workspace,
                                                             picks: $threads, maximum: ChatMirrorComparison.maximumThreads)
                            } label: {
                                LabeledContent("会话", value: threads.isEmpty ? "未选择" : "\(threads.count) 个")
                            }
                        }
                        DatePicker("开始日期", selection: $start, displayedComponents: .date)
                        DatePicker("结束日期", selection: $end, displayedComponents: .date)
                        Toggle("包含未撤回的纯文本正文", isOn: $includeText)
                        Button("核对导出范围", systemImage: "checklist") { review() }
                            .disabled(!active || window == nil || selected.isEmpty || !scopeAllowed)
                    } footer: {
                        Text("只导出所选会话已同步且有服务端标识的记录。一次最多 16 个会话、5,000 条消息。不包含附件、引用原文、撤回快照、聊天草稿或账号凭据。")
                    }
                    .disabled(preparing != nil || export != nil)
                    if let plan {
                        Section("将写入镜像") {
                            LabeledContent("消息", value: "\(plan.count) 条")
                            LabeledContent("纯文本正文", value: "\(plan.textCount) 条")
                            if plan.recallCount > 0 {
                                LabeledContent("仅保留撤回标记", value: "\(plan.recallCount) 条")
                            }
                            if chat == nil {
                                let counts = plan.threadCounts
                                ForEach(plan.threads.sorted(), id: \.self) { id in
                                    LabeledContent {
                                        Text("\(counts[id, default: 0]) 条")
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(verbatim: store.localConversationDisplayName(id))
                                            Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            Button {
                                save(plan)
                            } label: {
                                Label("保存副本到「文件」", systemImage: "square.and.arrow.down")
                                    .frame(minHeight: 44)
                            }
                            .disabled(!active || preparing != nil || export != nil)
                            if preparing != nil { ProgressView("正在准备 SQLite 副本…") }
                        }
                    }
                    if let status { Section { Text(status).foregroundStyle(.secondary) } }
                }
            } else {
                ContentUnavailableView("会话不可导出", systemImage: "lock", description: Text("请解锁并连接当前账号。"))
            }
        }
        .navigationTitle(chat == nil ? "导出多会话镜像" : "导出会话镜像")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .onChange(of: start) { reset() }
        .onChange(of: end) { reset() }
        .onChange(of: includeText) { reset() }
        .onChange(of: threads) { reset() }
        .onChange(of: lease) { reset() }
        .onChange(of: scopeAllowed) { if !scopeAllowed { reset() } }
        .onChange(of: store.snapshot.recalled) {
            if let plan, !ChatMirrorComparison.remainsExportable(plan, store: store) {
                reset()
                status = "已收到新的撤回记录，请重新核对导出范围。"
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            reset()
        }
        .onDisappear { reset() }
        .sheet(item: $export) { copy in
            if bound, let plan, let reviewedLease, lease == reviewedLease, scopeAllowed, plan.threads == selected,
               copy.ready, ChatMirrorComparison.remainsExportable(plan, store: store) {
                VerifiedAttachmentExporter(file: copy.staging, exportURL: copy.url) { saved in
                    guard export?.id == copy.id else { return }
                    export = nil
                    status = saved ? "已保存副本；可从镜像对比入口重新打开。" : "已取消保存。"
                }
            } else {
                ContentUnavailableView("镜像已不可保存", systemImage: "lock")
            }
        }
    }

    private func review() {
        guard active, scopeAllowed, let lease, let window else { return }
        reset()
        do {
            plan = try ChatMirrorComparison.prepareExport(threads: selected, window: window,
                                                          includesPlainText: includeText, store: store)
            reviewedLease = lease
        } catch ChatMirrorComparison.Issue.noRows {
            status = "所选日期没有可导出的消息。"
        } catch ChatMirrorComparison.Issue.overLimit {
            status = "超过副本上限。请减少会话、缩短日期范围，或关闭纯文本正文。"
        } catch {
            status = "未能核对所选会话。"
        }
    }

    private func save(_ plan: ChatMirrorComparison.ExportPlan) {
        guard active, scopeAllowed, plan.threads == selected, preparing == nil, export == nil,
              self.plan?.id == plan.id, let lease = workspace.shortcutDraftScope(store: store), lease == reviewedLease,
              ChatMirrorComparison.remainsExportable(plan, store: store) else { return }
        let request = UUID()
        ticket = request
        status = nil
        preparing = Task {
            defer {
                if ticket == request { ticket = nil; preparing = nil }
            }
            let worker = Task.detached(priority: .userInitiated) { try ChatMirrorComparison.encodeExport(plan) }
            do {
                let bytes = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                let copy = try await VerifiedStagedCopy.stage(bytes, name: "XiaoeMei-Mirror.sqlite",
                                                             maximum: ChatMirrorComparison.maximumExportBytes)
                guard ticket == request, active, !Task.isCancelled, self.plan?.id == plan.id,
                      workspace.shortcutDraftScope(store: store) == lease, scopeAllowed, plan.threads == selected, copy.ready,
                      ChatMirrorComparison.remainsExportable(plan, store: store) else { return }
                export = copy
            } catch {
                if ticket == request, active, !Task.isCancelled {
                    status = "未能生成副本，未保存任何内容。"
                }
            }
        }
    }

    private func reset() {
        ticket = nil
        preparing?.cancel()
        preparing = nil
        export = nil
        plan = nil
        reviewedLease = nil
        status = nil
    }
}
#endif
