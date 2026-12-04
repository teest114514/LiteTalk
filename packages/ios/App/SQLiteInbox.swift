import ChatStorage
import Darwin
import Foundation
import SQLite3

/// Per-account app-owned database. The v1 checkpoint remains untouched:
/// never consult it once the SQLite schema and initial state have committed.
struct SQLiteInbox: Sendable {
    struct Loaded {
        let snapshot: InboxSnapshot?
        let generation: Int64?

        init(snapshot: InboxSnapshot?, generation: Int64? = nil) {
            self.snapshot = snapshot
            self.generation = generation
        }
    }

    let legacy: DiskInbox
    #if XIAOMEI_INBOX_TESTS
    private let testPageLimit: (@Sendable () -> Int?)?

    init(legacy: DiskInbox, testPageLimit: (@Sendable () -> Int?)? = nil) {
        self.legacy = legacy
        self.testPageLimit = testPageLimit
    }
    #else
    init(legacy: DiskInbox) { self.legacy = legacy }
    #endif

    private func connect(create: Bool = false) throws -> Database {
        // Darwin's sandbox path can run through /var -> /private/var.
        // Resolve the app-owned directory, but never resolve the database leaf.
        var info = stat()
        guard directory.path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              let resolved = directory.path.withCString({ realpath($0, nil) }) else {
            throw InboxError.invalidSnapshot
        }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/" + url.lastPathComponent
        let db = try Database(path, create: create)
        #if XIAOMEI_INBOX_TESTS
        if let limit = testPageLimit?() { try db.exec("PRAGMA max_page_count=\(limit)") }
        #endif
        return db
    }

    var directory: URL { legacy.url.deletingPathExtension().appendingPathExtension("sqlite") }
    var url: URL { directory.appendingPathComponent("inbox.sqlite3") }
    // Keep the marker outside the SQLite directory so the entire database
    // directory can go missing without making a stale JSON look authoritative.
    private var migrationMarker: URL { legacy.url.deletingPathExtension().appendingPathExtension("sqlite-migrated") }

    private func wasMigrated() throws -> Bool {
        var info = stat()
        if migrationMarker.path.withCString({ lstat($0, &info) }) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw InboxError.invalidSnapshot }
            return true
        }
        guard errno == ENOENT else { throw InboxError.invalidSnapshot }
        return false
    }

    /// Must succeed before permitting any new cursor/message writes. If the
    /// app stops between copying v1 and writing this marker, nothing newer
    /// than the migration source has been committed by this release.
    func finishMigration() throws {
        guard try !wasMigrated() else { return }
        do {
            #if os(iOS)
            try Data([1]).write(to: migrationMarker, options: [.atomic, .completeFileProtection])
            #else
            try Data([1]).write(to: migrationMarker, options: .atomic)
            #endif
        } catch {
            if Self.isOutOfSpace(error) { throw InboxError.noSpace }
            throw error
        }
    }

    static func appSupport(for account: String) throws -> Self {
        Self(legacy: try DiskInbox.appSupport(for: account))
    }

    func load(account: String, light: Bool = false) throws -> Loaded {
        let migrated = try wasMigrated()
        var info = stat()
        let found = url.path.withCString { lstat($0, &info) }
        if found == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw InboxError.invalidSnapshot }
            // A writer may have been killed mid-transaction; opening read-write
            // (without CREATE) permits SQLite to recover a hot journal.
            let db = try connect()
            if let loaded = try db.transaction(writing: false, { () throws -> Loaded? in
                switch try db.schemaVersion() {
                case 0:
                    guard !migrated else { throw InboxError.missingDatabase }
                    guard try db.isUninitialized() else { throw InboxError.invalidSnapshot }
                    return nil
                case 1: return try db.load(account: account, readHistory: !light)
                case 2, 3, 4: return try db.load(account: account, readHistory: !light)
                default: throw InboxError.invalidSnapshot
                }
            }) {
                guard light, var snapshot = loaded.snapshot, let generation = loaded.generation,
                      try db.schemaVersion() >= 2 else { return loaded }
                snapshot.deferMessages { try readAll(account: account, generation: generation) }
                return .init(snapshot: snapshot, generation: generation)
            }
        } else if errno != ENOENT {
            throw InboxError.invalidSnapshot
        }
        guard !migrated else { throw InboxError.missingDatabase }
        guard let data = try legacy.load() else { return .init(snapshot: nil) }
        let snapshot = try JSONDecoder().decode(InboxSnapshot.self, from: data)
        try snapshot.validate(for: account)
        return .init(snapshot: snapshot)
    }

    /// Called after account/lease validation. Schema, all migrated rows and
    /// state become visible together or not at all.
    func initialize(_ snapshot: InboxSnapshot) throws -> Int64 {
        try snapshot.validate(for: snapshot.account, sqlite: true)
        do {
            #if os(iOS)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
            #else
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            #endif
        } catch {
            if Self.isOutOfSpace(error) { throw InboxError.noSpace }
            throw error
        }
        guard try !wasMigrated() else { throw InboxError.missingDatabase }
        let db = try connect(create: true)
        return try db.transaction(writing: true) {
            guard try db.schemaVersion() == 0, try db.isUninitialized() else {
                throw InboxError.conflictingReplay
            }
            try db.exec("""
                CREATE TABLE inbox_state (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    account TEXT NOT NULL, generation INTEGER NOT NULL CHECK (generation > 0),
                    cursor BLOB NOT NULL, value BLOB NOT NULL
                ) STRICT;
                CREATE TABLE messages (
                    thread TEXT NOT NULL, message TEXT NOT NULL, position INTEGER NOT NULL,
                    value BLOB NOT NULL, PRIMARY KEY(thread, message)
                ) STRICT, WITHOUT ROWID;
                CREATE INDEX messages_position ON messages(position);
                PRAGMA user_version = 1;
                """)
            try db.writeRows(snapshot.messages, replacing: [])
            try db.writeState(snapshot, generation: 1)
            return 1
        }
    }

    func deferHistory(_ metadata: InboxSnapshot, generation: Int64) -> InboxSnapshot {
        var state = metadata.metadata()
        let account = state.account
        state.deferMessages { try readAll(account: account, generation: generation) }
        return state
    }

    func recent(since: Date, account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE stamp>=? AND t.local=0 ORDER BY m.position
                """)
            try query.bind(since.timeIntervalSince1970, 1)
            var rows: [ChatMessage] = []
            while try query.step() { rows.append(try db.row(query, 0)) }
            return rows
        }
    }

    func readBoundary(thread: String, account: String, generation: Int64) throws -> ConversationReadBoundary? {
        try read(account, generation) { try $0.conversationBoundary(thread: thread, account: account) }
    }

    private func readAll(account: String, generation: Int64) throws -> [ChatMessage] {
        let db = try connect()
        return try db.transaction(writing: false) {
            try db.checkGeneration(account, generation)
            guard let snapshot = try db.load(account: account).snapshot else { throw InboxError.invalidSnapshot }
            return snapshot.messages
        }
    }

    func ensureTimeline(account: String, generation: Int64) throws {
        let db = try connect()
        if (3...4).contains(try db.schemaVersion()) { return }
        try db.transaction(writing: true) {
            try db.checkGeneration(account, generation)
            let version = try db.schemaVersion()
            if (3...4).contains(version) { return }
            guard version == 1 || version == 2 else { throw InboxError.invalidSnapshot }
            if version == 1 {
                guard let checkpoint = try db.load(account: account).snapshot else { throw InboxError.invalidSnapshot }
                try db.exec("""
                    CREATE TABLE message_timeline(
                        thread TEXT NOT NULL, message TEXT NOT NULL, service TEXT NOT NULL,
                        stamp REAL NOT NULL, tie TEXT NOT NULL, part INTEGER NOT NULL,
                        visible INTEGER NOT NULL, local INTEGER NOT NULL, pending INTEGER NOT NULL,
                        PRIMARY KEY(thread,message)
                    ) STRICT, WITHOUT ROWID;
                    CREATE INDEX timeline_order ON message_timeline(thread,stamp DESC,tie DESC,part DESC,message DESC)
                        WHERE visible=1;
                    CREATE INDEX timeline_recent ON message_timeline(stamp DESC);
                    CREATE INDEX timeline_service ON message_timeline(thread,service);
                    CREATE INDEX timeline_pending ON message_timeline(pending) WHERE pending<>0;
                    """)
                try db.indexRows(checkpoint.messages, recalled: checkpoint.recalled ?? [])
            }
            // The quote index stores ids only; backfill one row at a time.
            try db.exec("""
                CREATE TABLE message_quotes(
                    thread TEXT NOT NULL, message TEXT NOT NULL, target TEXT NOT NULL,
                    PRIMARY KEY(thread,message)
                ) STRICT, WITHOUT ROWID;
                CREATE INDEX quote_target ON message_quotes(thread,target);
                CREATE INDEX timeline_search_order ON message_timeline(stamp DESC,tie DESC,part DESC,message DESC,thread ASC)
                    WHERE visible=1;
                """)
            try db.backfillQuoteIndex()
            try db.exec("PRAGMA user_version=3")
        }
    }

    struct Page {
        let rows: [ChatMessage]
        let hasOlder: Bool
    }
    struct Summary {
        var threads: Set<String>
        var latest: [String: ChatMessage]
    }

    enum WindowRequest: @unchecked Sendable {
        case latest, older(ChatMessage), newer(ChatMessage), around(MessageKey), refresh([ChatMessage], includeLatest: Bool)
    }

    struct Window: @unchecked Sendable {
        var rows: [ChatMessage]
        var latest: [ChatMessage] = []
        var hasOlder = false
        var hasNewer = false
        var rowsByKey: [MessageKey: [ChatMessage]] = [:]
        var services: [MessageKey: [ChatMessage]] = [:]
        var readBoundary: ConversationReadBoundary?
        var didReadBoundary = false
    }

    func window(thread: String, request: WindowRequest, account: String, generation: Int64) throws -> Window {
        try read(account, generation) { db in
            var window: Window
            switch request {
            case .latest:
                let page = try db.page(thread: thread, boundaryRow: nil, newer: false, limit: 60)
                window = .init(rows: page.rows, hasOlder: page.hasOlder)
            case .older(let row):
                let page = try db.page(thread: thread, boundaryRow: row, newer: false, limit: 60)
                window = .init(rows: page.rows, hasOlder: page.hasOlder)
            case .newer(let row):
                let page = try db.page(thread: thread, boundaryRow: row, newer: true, limit: 60)
                window = .init(rows: page.rows, hasNewer: page.hasOlder)
            case .around(let key):
                guard key.threadID == thread,
                      let row = try db.timelineRow(key, visible: true) else { throw InboxError.invalidPayload }
                let older = try db.page(thread: thread, boundaryRow: row, newer: false, limit: 29)
                let newer = try db.page(thread: thread, boundaryRow: row, newer: true, limit: 30)
                window = .init(rows: older.rows + [row] + newer.rows, hasOlder: older.hasOlder, hasNewer: newer.hasOlder)
            case .refresh(let rows, let includeLatest):
                let found = try db.refreshedTimelineRows(rows, thread: thread)
                window = .init(rows: found)
                if includeLatest {
                    let page = try db.page(thread: thread, boundaryRow: nil, newer: false, limit: 60)
                    window.latest = page.rows
                    window.hasOlder = page.hasOlder
                }
            }
            // One read transaction serves the window, quote originals and
            // receipts. Remember misses as well as hits.
            for row in window.rows + window.latest {
                try Task.checkCancellation()
                window.rowsByKey[row.key] = [row]
                if let target = row.quoteKey {
                    if window.rowsByKey[target] == nil {
                        window.rowsByKey[target] = (try? db.timelineRow(target, visible: false)).map { [$0] } ?? []
                    }
                    if window.services[target] == nil {
                        window.services[target] = (try? db.timelineService(target)) ?? []
                    }
                }
                if row.outgoing, window.services[row.serviceKey] == nil {
                    window.services[row.serviceKey] = (try? db.timelineService(row.serviceKey)) ?? []
                }
            }
            switch request {
            case .latest, .around, .refresh:
                window.readBoundary = try? db.conversationBoundary(thread: thread, account: account)
                window.didReadBoundary = true
            default: break
            }
            return window
        }
    }

    func page(thread: String, before: ChatMessage? = nil, after: ChatMessage? = nil, limit: Int = 60,
              account: String, generation: Int64) throws -> Page {
        try read(account, generation) { db in
            try db.page(thread: thread, boundaryRow: before ?? after, newer: after != nil, limit: limit)
        }
    }

    func serviceRows(_ key: MessageKey, account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.service=? ORDER BY m.position
                """)
            try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
            var rows: [ChatMessage] = []
            while try query.step() { rows.append(try db.row(query, 0)) }
            return rows
        }
    }

    func visibleRows(_ keys: [MessageKey], account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.message=? AND t.visible=1
                """)
            var rows: [ChatMessage] = []
            for key in keys {
                try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
                if try query.step() { rows.append(try db.row(query, 0)) }
                try query.reset()
            }
            return rows
        }
    }

    func syncedCount(account: String, generation: Int64) throws -> Int {
        try read(account, generation) { db in
            let query = try db.prepare("SELECT count(*) FROM message_timeline WHERE local=0")
            guard try query.step() else { throw InboxError.invalidSnapshot }
            return Int(query.int(0))
        }
    }

    func visibleRow(_ key: MessageKey, account: String, generation: Int64) throws -> ChatMessage? {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.message=? AND t.visible=1
                """)
            try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
            return try query.step() ? db.row(query, 0) : nil
        }
    }

    func summaries(account: String, generation: Int64) throws -> Summary {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT threads.thread, m.value FROM (SELECT DISTINCT thread FROM messages) AS threads
                LEFT JOIN messages m ON m.thread=threads.thread AND m.message=(
                    SELECT message FROM message_timeline WHERE thread=threads.thread AND visible=1
                    ORDER BY stamp DESC,tie DESC,part DESC,message DESC LIMIT 1
                )
                """)
            var summary = Summary(threads: [], latest: [:])
            while try query.step() {
                let thread = try query.text(0)
                summary.threads.insert(thread)
                if !query.isNull(1) { summary.latest[thread] = try db.row(query, 1) }
            }
            return summary
        }
    }

    struct SyncSelection: @unchecked Sendable {
        var rows: [ChatMessage]
        var knownThreads: Set<String>
    }

    func syncSelection(keys: Set<MessageKey>, recalls: Set<MessageKey>, threads: Set<String>,
                       account: String, generation: Int64, payments: [PaymentUpdate] = []) throws -> SyncSelection {
        try read(account, generation) { db in
            let raw = try db.prepare("SELECT value,position FROM messages WHERE thread=? AND message=?")
            let linked = try db.prepare("""
                SELECT m.value,m.position FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.service=?
                UNION ALL
                SELECT m.value,m.position FROM message_quotes q JOIN messages m USING(thread,message)
                WHERE q.thread=? AND q.target=?
                """)
            var rows: [MessageKey: (ChatMessage, Int64)] = [:]
            for key in keys {
                try Task.checkCancellation()
                try raw.bind(key.threadID, 1); try raw.bind(key.serverOrLocalID, 2)
                if try raw.step() { rows[key] = (try db.row(raw, 0), raw.int(1)) }
                try raw.reset()
            }
            for key in recalls {
                try Task.checkCancellation()
                try linked.bind(key.threadID, 1); try linked.bind(key.serverOrLocalID, 2)
                try linked.bind(key.threadID, 3); try linked.bind(key.serverOrLocalID, 4)
                while try linked.step() {
                    try Task.checkCancellation()
                    let row = try db.row(linked, 0)
                    rows[row.key] = (row, linked.int(1))
                }
                try linked.reset()
            }
            if !payments.isEmpty {
                let payment = try db.prepare("""
                    SELECT value,position,json_extract(CAST(value AS TEXT),'$.applicationMessage.paymentKey')
                    FROM messages WHERE thread=?
                    AND json_type(CAST(value AS TEXT),'$.applicationMessage.paymentKey')='text'
                    """)
                for (thread, updates) in Dictionary(grouping: payments, by: \.thread) {
                    let keys = Set(updates.map(\.key))
                    try Task.checkCancellation()
                    try payment.bind(thread, 1)
                    while try payment.step() {
                        try Task.checkCancellation()
                        guard keys.contains(try payment.text(2)) else { continue }
                        let row = try db.row(payment, 0)
                        rows[row.key] = (row, payment.int(1))
                    }
                    try payment.reset()
                }
            }
            let existing = try db.prepare("SELECT 1 FROM messages WHERE thread=? LIMIT 1")
            var known = Set<String>()
            for thread in threads {
                try existing.bind(thread, 1)
                if try existing.step() { known.insert(thread) }
                try existing.reset()
            }
            return .init(rows: rows.values.sorted { $0.1 < $1.1 }.map(\.0), knownThreads: known)
        }
    }

    func coveredUnread(_ keys: Set<MessageKey>, thread: String, through stamp: UInt32,
                       account: String, generation: Int64) throws -> Set<MessageKey> {
        try read(account, generation) { db in
            let query = try db.prepare("SELECT 1 FROM message_timeline WHERE thread=? AND message=? AND stamp<=?")
            var covered = Set<MessageKey>()
            for key in keys where key.threadID == thread {
                try query.bind(thread, 1); try query.bind(key.serverOrLocalID, 2); try query.bind(Double(stamp), 3)
                if try query.step() { covered.insert(key) }
                try query.reset()
            }
            return covered
        }
    }

    func changedSummaries(threads: Set<String>, account: String, generation: Int64) throws -> Summary {
        try read(account, generation) { db in
            let existing = try db.prepare("SELECT 1 FROM messages WHERE thread=? LIMIT 1")
            var result = Summary(threads: [], latest: [:])
            for thread in threads {
                try existing.bind(thread, 1)
                let present = try existing.step()
                try existing.reset()
                if !present { continue }
                result.threads.insert(thread)
                if let row = try db.page(thread: thread, boundaryRow: nil, newer: false, limit: 1).rows.first {
                    result.latest[thread] = row
                }
            }
            return result
        }
    }

    /// A derived index can be built in small transactions while chats keep
    /// running. v4 writes maintain the index even before backfill finishes.
    func buildSearchBatch(account: String, limit: Int = 256) throws -> Bool {
        guard (1...512).contains(limit) else { throw InboxError.invalidPayload }
        try Task.checkCancellation()
        let db = try connect()
        if try db.schemaVersion() == 4, try db.searchProgress().ready {
            try db.checkAccount(account)
            return true
        }
        return try db.transaction(writing: true) {
            try db.checkAccount(account)
            switch try db.schemaVersion() {
            case 3:
                try db.exec("""
                    CREATE TABLE message_search_ids(
                        rowid INTEGER PRIMARY KEY, thread TEXT NOT NULL, message TEXT NOT NULL,
                        UNIQUE(thread,message)
                    ) STRICT;
                    CREATE VIRTUAL TABLE message_search_fts USING fts5(tokens, tokenize='ascii', columnsize=0);
                    CREATE TABLE message_search_state(
                        singleton INTEGER PRIMARY KEY CHECK(singleton=1), thread TEXT NOT NULL,
                        message TEXT NOT NULL, ready INTEGER NOT NULL CHECK(ready IN(0,1))
                    ) STRICT;
                    INSERT INTO message_search_state VALUES(1,'','',0);
                    PRAGMA user_version=4;
                    """)
            case 4: break
            default: throw InboxError.invalidSnapshot
            }
            let progress = try db.searchProgress()
            if progress.ready { return true }
            guard let checkpoint = try db.load(account: account, readHistory: false).snapshot else {
                throw InboxError.invalidSnapshot
            }
            let query = try db.prepare("""
                SELECT t.thread,t.message,m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE (t.thread,t.message)>(?,?) AND t.visible=1
                ORDER BY t.thread,t.message LIMIT ?
                """)
            try query.bind(progress.thread, 1); try query.bind(progress.message, 2)
            try query.bind(Int64(limit), 3)
            let writer = try MessageSearchWriter(db: db)
            var thread = progress.thread, message = progress.message
            var count = 0
            while try query.step() {
                try Task.checkCancellation()
                thread = try query.text(0); message = try query.text(1)
                let row = try db.row(query, 2)
                guard row.threadID == thread, row.id == message else { throw InboxError.invalidSnapshot }
                try writer.set(row, include: checkpoint.recalled?.contains(row.serviceKey) != true)
                count += 1
            }
            let ready = count < limit
            let checkpointUpdate = try db.prepare("UPDATE message_search_state SET thread=?,message=?,ready=? WHERE singleton=1")
            try checkpointUpdate.bind(thread, 1); try checkpointUpdate.bind(message, 2)
            try checkpointUpdate.bind(Int64(ready ? 1 : 0), 3)
            try checkpointUpdate.finish()
            try Task.checkCancellation()
            return ready
        }
    }

    func scanSearchMatches(_ term: String, account: String, generation: Int64,
                           includes: (String) throws -> Bool, visit: (ChatMessage) throws -> Void) throws {
        guard let phrase = MessageSearchTokens.phrase(term) else { return }
        try read(account, generation) { db in
            guard try db.schemaVersion() == 4, try db.searchProgress().ready else { throw InboxError.invalidSnapshot }
            let query = try db.prepare("""
                SELECT ids.thread,m.value FROM message_search_fts f
                CROSS JOIN message_search_ids ids ON ids.rowid=f.rowid
                CROSS JOIN message_timeline t ON t.thread=ids.thread AND t.message=ids.message
                CROSS JOIN messages m ON m.thread=ids.thread AND m.message=ids.message
                WHERE message_search_fts MATCH ? AND t.visible=1
                """)
            try query.bind(phrase, 1)
            while try query.step() {
                try Task.checkCancellation()
                let thread = try query.text(0)
                if try includes(thread) { try visit(db.row(query, 1)) }
            }
        }
    }

    /// Stream visible rows in presentation order; do not materialize a
    /// second copy of the account or decode rows outside the requested scope.
    func scanVisible(account: String, generation: Int64,
                     includes: (String) throws -> Bool, visit: (ChatMessage) throws -> Void) throws {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT t.thread,m.value FROM message_timeline t
                JOIN messages m USING(thread,message) WHERE visible=1
                ORDER BY t.stamp DESC,t.tie DESC,t.part DESC,t.message DESC,t.thread ASC
                """)
            while try query.step() {
                try Task.checkCancellation()
                let thread = try query.text(0)
                if try includes(thread) { try visit(db.row(query, 1)) }
            }
        }
    }

    func privateFilesForDestruction(thread: String, account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT value FROM messages WHERE thread=?
                    AND json_extract(CAST(value AS TEXT),'$.attachedFile.name') GLOB '*.xmepriv'
                """)
            try query.bind(thread, 1)
            var rows: [ChatMessage] = []
            while try query.step() {
                let row = try db.row(query, 0)
                if let name = row.attachedFile?.name, PrivateMessageCodec.id(for: name) != nil { rows.append(row) }
            }
            return rows
        }
    }

    func destroyPrivateFiles(_ state: InboxSnapshot, thread: String, keys: Set<MessageKey>,
                             generation: Int64) throws -> Int64 {
        guard generation > 0, generation < Int64.max, try wasMigrated(),
              keys.allSatisfy({ $0.threadID == thread }) else { throw InboxError.invalidSnapshot }
        let db = try connect()
        try db.exec("PRAGMA secure_delete=ON")
        return try db.transaction(writing: true) {
            try db.checkGeneration(state.account, generation)
            let version = try db.schemaVersion()
            guard (3...4).contains(version) else { throw InboxError.invalidSnapshot }
            let messages = try db.prepare("DELETE FROM messages WHERE thread=? AND message=?")
            let timeline = try db.prepare("DELETE FROM message_timeline WHERE thread=? AND message=?")
            let quote = try db.prepare("DELETE FROM message_quotes WHERE thread=? AND message=?")
            let work = try db.hasMediaArrivals() ?
                db.prepare("DELETE FROM received_media_work WHERE thread=? AND message=?") : nil
            let search = version == 4 ? try MessageSearchWriter(db: db) : nil
            for key in keys {
                for delete in [messages, timeline, quote, work].compactMap({ $0 }) {
                    try delete.bind(thread, 1)
                    try delete.bind(key.serverOrLocalID, 2)
                    try delete.finish()
                }
                try search?.remove(key)
            }
            try db.writeState(state, generation: generation + 1)
            return generation + 1
        }
    }

    func allMessageKeys(in thread: String, account: String, generation: Int64) throws -> Set<MessageKey> {
        try read(account, generation) { db in
            let query = try db.prepare("SELECT value FROM messages WHERE thread=?")
            try query.bind(thread, 1)
            var keys: Set<MessageKey> = []
            while try query.step() {
                let row = try db.row(query, 0)
                keys.insert(row.key)
                keys.insert(row.serviceKey)
            }
            return keys
        }
    }

    func deleteConversation(_ state: InboxSnapshot, thread: String, generation: Int64) throws -> Int64 {
        guard generation > 0, generation < Int64.max, try wasMigrated(),
              !thread.isEmpty else { throw InboxError.invalidSnapshot }
        let db = try connect()
        try db.exec("PRAGMA secure_delete=ON")
        return try db.transaction(writing: true) {
            try db.checkGeneration(state.account, generation)
            let version = try db.schemaVersion()
            guard (3...4).contains(version) else { throw InboxError.invalidSnapshot }
            if version == 4 {
                let search = try MessageSearchWriter(db: db)
                try search.removeThread(thread, in: db)
            }
            for sql in [
                "DELETE FROM messages WHERE thread=?",
                "DELETE FROM message_timeline WHERE thread=?",
                "DELETE FROM message_quotes WHERE thread=?",
            ] {
                let stmt = try db.prepare(sql)
                try stmt.bind(thread, 1)
                try stmt.finish()
            }
            if try db.hasMediaArrivals() {
                let work = try db.prepare("DELETE FROM received_media_work WHERE thread=?")
                try work.bind(thread, 1)
                try work.finish()
            }
            let checkLocal = try db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='local_records'")
            if try checkLocal.step() {
                let reading = try db.prepare("DELETE FROM local_records WHERE collection='reading' AND id=?")
                try reading.bind(thread, 1)
                try reading.finish()
            }
            try db.writeState(state, generation: generation + 1)
            return generation + 1
        }
    }

    func privateFileRows(thread: String, account: String, generation: Int64, offset: Int,
                         recalled: Set<String>) throws -> [ChatMessage] {
        guard (0...100_000).contains(offset) else { throw InboxError.overLimit }
        let recallIDs = String(decoding: try JSONEncoder().encode(recalled.sorted()), as: UTF8.self)
        return try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.visible=1 AND t.local=0
                    AND t.service NOT IN (SELECT value FROM json_each(?))
                    AND json_extract(CAST(m.value AS TEXT),'$.attachedFile.name') GLOB '*.xmepriv'
                ORDER BY t.stamp DESC,t.tie DESC,t.part DESC,t.message DESC LIMIT 60 OFFSET ?
                """)
            try query.bind(thread, 1); try query.bind(recallIDs, 2); try query.bind(Int64(offset), 3)
            var result: [ChatMessage] = []
            while try query.step() { result.append(try db.row(query, 0)) }
            return result
        }
    }

    /// Resolve only local metadata for already recalled service IDs. Include
    /// sent rows whose synchronized counterpart was redacted on first arrival.
    func privateFileRecalls(thread: String, account: String, generation: Int64,
                            recalled: Set<String>) throws -> [PrivateMessageCodec.AttachmentIdentity: Date] {
        guard !recalled.isEmpty else { return [:] }
        let recallIDs = String(decoding: try JSONEncoder().encode(recalled.sorted()), as: UTF8.self)
        return try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT json_extract(CAST(m.value AS TEXT),'$.attachedFile.name'),
                       json_extract(CAST(m.value AS TEXT),'$.outgoing'),
                       json_extract(CAST(m.value AS TEXT),'$.attachedFile.byteCount'), t.stamp
                FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE t.thread=? AND t.service IN (SELECT value FROM json_each(?))
                    AND json_extract(CAST(m.value AS TEXT),'$.attachedFile.name') GLOB '*.xmepriv'
                """)
            try query.bind(thread, 1); try query.bind(recallIDs, 2)
            var result: [PrivateMessageCodec.AttachmentIdentity: Date] = [:]
            while try query.step() {
                guard let file = PrivateMessageCodec.AttachmentIdentity(filename: try query.text(0),
                    outgoing: query.int(1) != 0, bytes: Int(exactly: query.int(2))) else { continue }
                let date = Date(timeIntervalSince1970: query.double(3))
                result[file] = min(result[file] ?? date, date)
            }
            return result
        }
    }

    func selectedRows(_ keys: Set<MessageKey>, account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("SELECT value FROM messages WHERE thread=? AND message=?")
            var rows: [ChatMessage] = []
            for key in keys {
                try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
                if try query.step() { rows.append(try db.row(query, 0)) }
                try query.reset()
            }
            return rows
        }
    }

    func hasPending(_ flag: Int64, account: String, generation: Int64) throws -> Bool {
        try read(account, generation) { db in
            let query = try db.prepare("SELECT 1 FROM message_timeline WHERE pending<>0 AND (pending & ?)<>0 LIMIT 1")
            try query.bind(flag, 1)
            return try query.step()
        }
    }

    func pending(_ flag: Int64, account: String, generation: Int64) throws -> [ChatMessage] {
        try read(account, generation) { db in
            let query = try db.prepare("""
                SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
                WHERE pending<>0 AND (pending & ?)<>0 ORDER BY m.position
                """)
            try query.bind(flag, 1)
            var rows: [ChatMessage] = []
            while try query.step() { rows.append(try db.row(query, 0)) }
            return rows
        }
    }

    private func read<T>(_ account: String, _ generation: Int64, _ body: (Database) throws -> T) throws -> T {
        let db = try connect()
        return try db.transaction(writing: false) {
            try db.checkGeneration(account, generation)
            return try body(db)
        }
    }

    /// A narrow sync only owns the message keys it validated. No omitted
    /// history row can be treated as a deletion.
    func saveChanges(_ state: InboxSnapshot, rows: [ChatMessage], generation: Int64,
                     newlyRecalled: Set<MessageKey> = [], mediaArrivals: [MessageKey] = [],
                     cancellable: Bool = false) throws -> Int64 {
        guard generation > 0, generation < Int64.max, try wasMigrated() else { throw InboxError.invalidSnapshot }
        let db = try connect()
        if cancellable { try Task.checkCancellation() }
        return try db.transaction(writing: true) {
            try db.checkGeneration(state.account, generation)
            let version = try db.schemaVersion()
            guard (3...4).contains(version) else { throw InboxError.invalidSnapshot }
            let changed = try db.upsertChanges(rows)
            try db.updateTimeline(changed.union(newlyRecalled), recalled: state.recalled ?? [], updateSearch: version == 4)
            try db.writeState(state, generation: generation + 1)
            try db.recordMediaArrivals(mediaArrivals)
            if cancellable { try Task.checkCancellation() }
            return generation + 1
        }
    }

    func save(_ snapshot: InboxSnapshot, replacing previous: InboxSnapshot, generation: Int64,
              mediaArrivals: [MessageKey] = [], cancellable: Bool = false) throws -> Int64 {
        guard snapshot.account == previous.account, generation > 0, generation < Int64.max else {
            throw InboxError.invalidSnapshot
        }
        guard try wasMigrated() else { throw InboxError.invalidSnapshot }
        let db = try connect()
        if cancellable { try Task.checkCancellation() }
        return try db.transaction(writing: true) {
            let version = try db.schemaVersion()
            guard (1...4).contains(version) else { throw InboxError.invalidSnapshot }
            try db.checkGeneration(snapshot.account, generation)
            var affected = (snapshot.recalled ?? []).subtracting(previous.recalled ?? [])
            if !snapshot.sharesMessages(with: previous) {
                affected.formUnion(try db.writeRows(snapshot.checkedMessages(), replacing: previous.checkedMessages(),
                                                    indexed: version >= 2, quotes: version >= 3, search: version == 4))
            } else {
                try db.validateNewUnread((snapshot.unreadMessageKeys ?? []).subtracting(previous.unreadMessageKeys ?? []))
            }
            if version >= 2 {
                try db.updateTimeline(affected, recalled: snapshot.recalled ?? [], updateSearch: version == 4)
            }
            try db.writeState(snapshot, generation: generation + 1)
            try db.recordMediaArrivals(mediaArrivals)
            if cancellable { try Task.checkCancellation() }
            return generation + 1
        }
    }

    /// Queue metadata only. The protected media locator stays with its message.
    struct MediaArrival: Equatable, Sendable {
        let id: Int64
        let key: MessageKey
        let completed: Int64
        let retryBit: Int64
        let attempts: Int64
        let readyAt: Date

        func updated(bit: Int64, retry: Bool, now: Date) -> (mask: Int64, retryBit: Int64, attempts: Int64, next: Date) {
            let count = retryBit == bit ? attempts + 1 : 1
            if retry && count < 3 {
                return (completed, bit, count, now.addingTimeInterval(count == 1 ? 5 : 15))
            }
            return (completed | bit, 0, 0, now)
        }
    }

    func nextMediaArrival(account: String) throws -> MediaArrival? {
        try mediaArrivals(account: account, limit: 1).first
    }

    func mediaArrivals(account: String, after: MediaArrival? = nil, limit: Int = 16) throws -> [MediaArrival] {
        let db = try connect()
        try db.checkMediaAccount(account)
        guard try db.hasMediaArrivals() else { return [] }
        let query = try db.prepare("""
            SELECT id,thread,message,completed,retry_bit,attempts,ready_at
            FROM received_media_work WHERE (ready_at,id) > (?,?)
            ORDER BY ready_at,id LIMIT ?
            """)
        try query.bind(after?.readyAt.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude, 1)
        try query.bind(after?.id ?? 0, 2)
        try query.bind(Int64(max(1, min(32, limit))), 3)
        var arrivals: [MediaArrival] = []
        while try query.step() {
            arrivals.append(.init(id: query.int(0), key: .init(threadID: try query.text(1), serverOrLocalID: try query.text(2)),
                completed: query.int(3), retryBit: query.int(4), attempts: query.int(5),
                readyAt: Date(timeIntervalSince1970: query.double(6))))
        }
        return arrivals
    }

    func updateMediaArrival(_ arrival: MediaArrival, account: String, bit: Int64?, retry: Bool = false,
                            now: Date = .now) throws {
        let db = try connect()
        try db.transaction(writing: true) {
            try db.checkMediaAccount(account)
            guard try db.hasMediaArrivals() else { return }
            if let bit {
                let updated = arrival.updated(bit: bit, retry: retry, now: now)
                let update = try db.prepare("UPDATE received_media_work SET completed=?,retry_bit=?,attempts=?,ready_at=? WHERE id=? AND completed=? AND retry_bit=? AND attempts=?")
                try update.bind(updated.mask, 1); try update.bind(updated.retryBit, 2)
                try update.bind(updated.attempts, 3); try update.bind(updated.next.timeIntervalSince1970, 4)
                try update.bind(arrival.id, 5); try update.bind(arrival.completed, 6)
                try update.bind(arrival.retryBit, 7); try update.bind(arrival.attempts, 8)
                try update.finish()
            } else {
                let remove = try db.prepare("DELETE FROM received_media_work WHERE id=?")
                try remove.bind(arrival.id, 1); try remove.finish()
            }
        }
    }

    func clearMediaArrivals(account: String, mask: Int64? = nil) throws {
        let db = try connect()
        try db.transaction(writing: true) {
            try db.checkMediaAccount(account)
            guard try db.hasMediaArrivals() else { return }
            if let mask {
                let update = try db.prepare("""
                    UPDATE received_media_work SET completed=completed|?,
                        attempts=CASE WHEN (retry_bit & ?) != 0 THEN 0 ELSE attempts END,
                        ready_at=CASE WHEN (retry_bit & ?) != 0 THEN 0 ELSE ready_at END,
                        retry_bit=CASE WHEN (retry_bit & ?) != 0 THEN 0 ELSE retry_bit END
                    """)
                for index: Int32 in 1...4 { try update.bind(mask, index) }
                try update.finish()
            } else {
                try db.exec("DELETE FROM received_media_work")
            }
        }
    }

    // Additive, independently migrated data. These writes never update the
    // inbox generation, and do not read the message history or its indexes.
    enum LocalCollection: String { case reading, friendRequests, stickerActions, callActions, moments }

    struct LocalRecord: Equatable, Sendable {
        let key: String
        let value: Data

        init(key: String, value: Data) {
            self.key = key
            self.value = value
        }

        init<T: Encodable>(key: String, record: T) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            self.init(key: key, value: try encoder.encode(record))
        }
    }

    private func localDatabase(_ account: String, writing: Bool, _ body: (Database) throws -> Void) throws {
        guard try wasMigrated() else { throw InboxError.missingDatabase }
        let db = try connect()
        try db.transaction(writing: writing) {
            try db.checkAccount(account)
            try body(db)
        }
    }

    /// nil means not migrated, not "migrated but empty".
    func localRecords(_ account: String, _ collection: LocalCollection, key: String? = nil) throws -> [LocalRecord]? {
        var result: [LocalRecord]?
        try localDatabase(account, writing: false) { db in
            guard try db.hasLocalRecords(collection) else { return }
            let query = try db.prepare(key == nil
                ? "SELECT id,value FROM local_records WHERE collection=? ORDER BY position"
                : "SELECT id,value FROM local_records WHERE collection=? AND id=?")
            try query.bind(collection.rawValue, 1)
            if let key { try query.bind(key, 2) }
            var rows: [LocalRecord] = []
            while try query.step() { rows.append(.init(key: try query.text(0), value: try query.blob(1))) }
            result = rows
        }
        return result
    }

    /// Persist a validated import and its marker in the same transaction.
    /// Once committed, never fall back to the original independently writable file.
    @discardableResult
    func importLocalRecords(_ account: String, _ collection: LocalCollection, rows: [LocalRecord]) throws -> Bool {
        var imported = false
        try localDatabase(account, writing: true) { db in
            guard try !db.hasLocalRecords(collection) else { return }
            try db.exec("""
                CREATE TABLE IF NOT EXISTS local_record_imports(collection TEXT PRIMARY KEY) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS local_records(
                    collection TEXT NOT NULL, id TEXT NOT NULL, position INTEGER NOT NULL, value BLOB NOT NULL,
                    PRIMARY KEY(collection,id)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS local_records_order ON local_records(collection,position);
                """)
            let statement = try db.prepare("INSERT INTO local_record_imports(collection) VALUES(?)")
            try statement.bind(collection.rawValue, 1); try statement.finish()
            try db.changeLocalRecords(collection, from: [], to: rows)
            imported = true
        }
        return imported
    }

    /// Update only changed rows. Compare the small operational journal to
    /// its previously read state so a second writer can't undo an admission.
    func changeLocalRecords(_ account: String, _ collection: LocalCollection, from old: [LocalRecord],
                            to next: [LocalRecord]) throws {
        try localDatabase(account, writing: true) { db in
            guard try db.hasLocalRecords(collection) else { throw InboxError.invalidSnapshot }
            let query = try db.prepare("SELECT id,value FROM local_records WHERE collection=? ORDER BY position")
            try query.bind(collection.rawValue, 1)
            var index = 0
            while try query.step() {
                guard index < old.count, try old[index].key == query.text(0), try old[index].value == query.blob(1)
                else { throw InboxError.conflictingReplay }
                index += 1
            }
            guard old.count == index else { throw InboxError.conflictingReplay }
            try db.changeLocalRecords(collection, from: old, to: next)
        }
    }

    /// Retained Moments history is separate from the server's settled state.
    /// Indexed, bounded reads and row upserts share the existing account database.
    func momentsRecords(_ account: String, before: Int64? = nil, limit: Int = 500) throws -> [LocalRecord] {
        var rows: [LocalRecord] = []
        try localDatabase(account, writing: false) { db in
            guard try db.hasLocalRecords(.moments) else { return }
            let q = try db.prepare("SELECT id,value,length(value) FROM local_records WHERE collection='moments' AND position<=? ORDER BY position DESC,id DESC LIMIT ?")
            try q.bind(before ?? Int64.max, 1); try q.bind(Int64(min(500, max(1, limit)) + 1), 2)
            var bytes: Int64 = 0
            while try q.step() {
                let size = q.int(2)
                guard size >= 0, size <= 2 * 1024 * 1024, bytes + size <= 24 * 1024 * 1024 else { throw InboxError.invalidSnapshot }
                bytes += size
                rows.append(.init(key: try q.text(0), value: try q.blob(1)))
            }
        }
        return rows
    }

    func upsertMoments(_ account: String, rows: [(LocalRecord, Int64)]) throws {
        guard rows.count <= 501, Set(rows.map { $0.0.key }).count == rows.count,
              rows.allSatisfy({ !$0.0.key.isEmpty && $0.0.key.utf8.count <= 32 && $0.0.value.count <= 2 * 1024 * 1024 })
        else { throw InboxError.invalidSnapshot }
        _ = try importLocalRecords(account, .moments, rows: [])
        try localDatabase(account, writing: true) { db in
            let q = try db.prepare("""
                INSERT INTO local_records(collection,id,position,value) VALUES('moments',?,?,?)
                ON CONFLICT(collection,id) DO UPDATE SET position=excluded.position,value=excluded.value
                WHERE local_records.value<>excluded.value
                """)
            for (row, position) in rows {
                try q.bind(row.key, 1); try q.bind(position, 2); try q.bind(row.value, 3); try q.finish()
            }
        }
    }

    func deleteMoments(_ account: String, ids: [String]) throws {
        guard !ids.isEmpty, ids.count <= 501,
              ids.allSatisfy({ !$0.isEmpty && $0 != "cursor" && $0.utf8.count <= 32 })
        else { return }
        try localDatabase(account, writing: true) { db in
            guard try db.hasLocalRecords(.moments) else { return }
            let remove = try db.prepare("DELETE FROM local_records WHERE collection='moments' AND id=?")
            for id in ids {
                try remove.bind(id, 1)
                try remove.finish()
            }
        }
    }

    func saveReadingPosition(_ account: String, thread: String, key: MessageKey?, limit: Int) throws {
        try localDatabase(account, writing: true) { db in
            guard try db.hasLocalRecords(.reading) else { throw InboxError.invalidSnapshot }
            let scope = LocalCollection.reading.rawValue
            if let key {
                let upsert = try db.prepare("""
                    INSERT INTO local_records(collection,id,position,value)
                    VALUES(?,?,(SELECT COALESCE(MAX(position),-1)+1 FROM local_records WHERE collection=?),?)
                    ON CONFLICT(collection,id) DO UPDATE SET position=excluded.position, value=excluded.value
                    WHERE value<>excluded.value
                    """)
                try upsert.bind(scope, 1); try upsert.bind(thread, 2); try upsert.bind(scope, 3)
                try upsert.bind(JSONEncoder().encode(key), 4); try upsert.finish()
                let prune = try db.prepare("""
                    DELETE FROM local_records WHERE collection=? AND id IN(
                        SELECT id FROM local_records WHERE collection=? ORDER BY position DESC LIMIT -1 OFFSET ?)
                    """)
                try prune.bind(scope, 1); try prune.bind(scope, 2); try prune.bind(Int64(limit), 3); try prune.finish()
            } else {
                let remove = try db.prepare("DELETE FROM local_records WHERE collection=? AND id=?")
                try remove.bind(scope, 1); try remove.bind(thread, 2); try remove.finish()
            }
        }
    }

    func footprint() -> LocalStorageFootprint {
        var size = LocalStorageFootprint()
        size.merge(.read(at: directory)) // includes any active rollback journal
        size.merge(.read(at: migrationMarker, directory: false))
        return size
    }

    func retainedLegacyFootprint() -> LocalStorageFootprint? { .read(at: legacy.url, directory: false) }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { isOutOfSpace($0) } ?? false
    }
}

typealias MediaCacheIndex = ChatStorage.MediaCacheIndex

extension ChatStorage.MediaCacheIndex {
    init(directory: URL) throws {
        try self.init(directory: directory, maximumBytes: AttachedFile.maxDownloadBytes)
    }
}

private typealias Database = SQLiteConnection
private typealias Statement = SQLiteStatement

private extension SQLiteConnection {
    func checkMediaAccount(_ account: String) throws {
        let query = try prepare("SELECT account FROM inbox_state WHERE singleton=1")
        guard try query.step(), try query.text(0) == account else { throw InboxError.invalidSnapshot }
    }

    func hasMediaArrivals() throws -> Bool {
        let query = try prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='received_media_work'")
        return try query.step()
    }

    func recordMediaArrivals(_ keys: [MessageKey]) throws {
        guard !keys.isEmpty else { return }
        try exec("""
        CREATE TABLE IF NOT EXISTS received_media_work(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            thread TEXT NOT NULL, message TEXT NOT NULL,
            completed INTEGER NOT NULL DEFAULT 0,
            retry_bit INTEGER NOT NULL DEFAULT 0,
            attempts INTEGER NOT NULL DEFAULT 0,
            ready_at REAL NOT NULL DEFAULT 0,
            UNIQUE(thread,message)
        );
        CREATE INDEX IF NOT EXISTS received_media_ready ON received_media_work(ready_at,id);
        """)
        let insert = try prepare("INSERT OR IGNORE INTO received_media_work(thread,message) VALUES(?,?)")
        for key in keys {
            try insert.bind(key.threadID, 1); try insert.bind(key.serverOrLocalID, 2)
            try insert.finish()
        }
        // Bound pending metadata without touching the canonical messages or files.
        try exec("DELETE FROM received_media_work WHERE id IN (SELECT id FROM received_media_work ORDER BY id DESC LIMIT -1 OFFSET 1024)")
    }

    func schemaVersion() throws -> Int64 {
        let query = try prepare("PRAGMA user_version")
        guard try query.step() else { throw InboxError.invalidSnapshot }
        return query.int(0)
    }

    func isUninitialized() throws -> Bool {
        let query = try prepare("SELECT 1 FROM sqlite_master LIMIT 1")
        return try !query.step()
    }

    func checkGeneration(_ account: String, _ generation: Int64) throws {
        let state = try prepare("SELECT 1 FROM inbox_state WHERE singleton=1 AND account=? AND generation=?")
        try state.bind(account, 1); try state.bind(generation, 2)
        guard try state.step() else { throw InboxError.conflictingReplay }
    }

    func checkAccount(_ account: String) throws {
        let state = try prepare("SELECT 1 FROM inbox_state WHERE singleton=1 AND account=?")
        try state.bind(account, 1)
        guard try state.step() else { throw InboxError.invalidSnapshot }
    }

    func hasLocalRecords(_ collection: SQLiteInbox.LocalCollection) throws -> Bool {
        let table = try prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='local_record_imports'")
        guard try table.step() else { return false }
        let query = try prepare("SELECT 1 FROM local_record_imports WHERE collection=?")
        try query.bind(collection.rawValue, 1)
        return try query.step()
    }

    func changeLocalRecords(_ collection: SQLiteInbox.LocalCollection, from old: [SQLiteInbox.LocalRecord],
                            to next: [SQLiteInbox.LocalRecord]) throws {
        let nextKeys = Set(next.map(\.key))
        guard nextKeys.count == next.count else { throw InboxError.invalidSnapshot }
        let remove = try prepare("DELETE FROM local_records WHERE collection=? AND id=?")
        for record in old where !nextKeys.contains(record.key) {
            try remove.bind(collection.rawValue, 1); try remove.bind(record.key, 2); try remove.finish()
        }
        let positions = Dictionary(uniqueKeysWithValues: old.enumerated().map { ($0.element.key, $0.offset) })
        let replace = try prepare("""
            INSERT INTO local_records(collection,id,position,value) VALUES(?,?,?,?)
            ON CONFLICT(collection,id) DO UPDATE SET position=excluded.position,value=excluded.value
            """)
        for (index, record) in next.enumerated() where positions[record.key] != index || old[index] != record {
            try replace.bind(collection.rawValue, 1); try replace.bind(record.key, 2)
            try replace.bind(Int64(index), 3); try replace.bind(record.value, 4); try replace.finish()
        }
    }

    func searchProgress() throws -> (thread: String, message: String, ready: Bool) {
        let query = try prepare("SELECT thread,message,ready FROM message_search_state WHERE singleton=1")
        guard try query.step() else { throw InboxError.invalidSnapshot }
        return (try query.text(0), try query.text(1), query.int(2) == 1)
    }

    func row(_ statement: Statement, _ column: Int32) throws -> ChatMessage {
        try JSONDecoder().decode(ChatMessage.self, from: statement.blob(column))
    }

    func load(account: String, readHistory: Bool = true) throws -> SQLiteInbox.Loaded {
        let state = try prepare("SELECT account, generation, cursor, value FROM inbox_state WHERE singleton=1")
        guard try state.step(), try state.text(0) == account, state.int(1) > 0 else {
            throw InboxError.invalidSnapshot
        }
        let generation = state.int(1)
        var snapshot = try JSONDecoder().decode(InboxSnapshot.self, from: state.blob(3))
        guard snapshot.messages.isEmpty, snapshot.cursor.isEmpty else { throw InboxError.invalidSnapshot }
        snapshot.cursor = Array(try state.blob(2))
        if !readHistory {
            try snapshot.validate(for: account, sqlite: true, partialRows: true)
            return .init(snapshot: snapshot, generation: generation)
        }
        let rows = try prepare("SELECT thread, message, position, value FROM messages ORDER BY position")
        // Scoped deletion leaves holes. Positions define order, not a row count.
        var lastPosition: Int64 = -1
        while try rows.step() {
            try Task.checkCancellation()
            let row = try JSONDecoder().decode(ChatMessage.self, from: rows.blob(3))
            guard try row.threadID == rows.text(0), try row.id == rows.text(1),
                  rows.int(2) > lastPosition
            else { throw InboxError.invalidSnapshot }
            lastPosition = rows.int(2)
            snapshot.messages.append(row)
        }
        try snapshot.validate(for: account, sqlite: true)
        return .init(snapshot: snapshot, generation: generation)
    }

    func validateNewUnread(_ keys: Set<MessageKey>) throws {
        guard !keys.isEmpty else { return }
        let query = try prepare("SELECT value FROM messages WHERE thread=? AND message=?")
        for key in keys {
            try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
            guard try query.step() else { throw InboxError.invalidSnapshot }
            let message = try row(query, 0)
            guard !message.isLocal, !message.outgoing else { throw InboxError.invalidSnapshot }
            try query.reset()
        }
    }

    func writeState(_ snapshot: InboxSnapshot, generation: Int64) throws {
        var metadata = snapshot
        metadata.messages = []
        metadata.cursor = []
        let query = try prepare("""
            INSERT INTO inbox_state(singleton, account, generation, cursor, value) VALUES(1, ?, ?, ?, ?)
            ON CONFLICT(singleton) DO UPDATE SET generation=excluded.generation, cursor=excluded.cursor,
            value=excluded.value
            """)
        try query.bind(snapshot.account, 1)
        try query.bind(generation, 2)
        try query.bind(Data(snapshot.cursor), 3)
        try query.bind(JSONEncoder().encode(metadata), 4)
        try query.finish()
    }

    static func sortFields(_ row: ChatMessage) -> (String, Int64) {
        let voice = row.attachedVoice?.localPart
        return (voice?.sequence.uuidString ?? row.id, Int64(voice?.index ?? 0))
    }

    private func timelineRowQuery() throws -> Statement {
        try prepare("""
            SELECT m.value FROM messages m JOIN message_timeline t USING(thread,message)
            WHERE m.thread=? AND m.message=? AND (?=0 OR t.visible=1)
            """)
    }

    func timelineRow(_ key: MessageKey, visible: Bool) throws -> ChatMessage? {
        let query = try timelineRowQuery()
        try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
        try query.bind(Int64(visible ? 1 : 0), 3)
        return try query.step() ? row(query, 0) : nil
    }

    func refreshedTimelineRows(_ previous: [ChatMessage], thread: String) throws -> [ChatMessage] {
        guard !previous.isEmpty else { return [] }
        let statement = try timelineRowQuery()
        let decoder = JSONDecoder()
        var result: [ChatMessage] = []
        result.reserveCapacity(previous.count)
        for row in previous {
            try Task.checkCancellation()
            guard row.threadID == thread else { throw InboxError.invalidPayload }
            try statement.bind(thread, 1); try statement.bind(row.id, 2)
            try statement.bind(Int64(1), 3)
            if try statement.step() {
                result.append(try decoder.decode(ChatMessage.self, from: statement.blob(0)))
            }
            try statement.reset()
        }
        result.sort(by: DemoStore.messageBefore)
        return result
    }

    func timelineService(_ key: MessageKey) throws -> [ChatMessage] {
        let query = try prepare("""
            SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
            WHERE t.thread=? AND t.service=? ORDER BY m.position
            """)
        try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
        var rows: [ChatMessage] = []
        while try query.step() { rows.append(try row(query, 0)) }
        return rows
    }

    func conversationBoundary(thread: String, account: String) throws -> ConversationReadBoundary? {
        let query = try prepare("""
            SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
            WHERE t.thread=? AND t.local=0 ORDER BY stamp DESC,m.position DESC
            """)
        try query.bind(thread, 1)
        while try query.step() {
            let message = try row(query, 0)
            guard !message.isSystemNotice, let time = UInt32(exactly: message.timestamp) else { continue }
            let boundary = ConversationReadBoundary(thread: thread, serverID: message.id, throughTime: time)
            if boundary.valid(own: account) { return boundary }
        }
        return nil
    }

    func page(thread: String, boundaryRow: ChatMessage?, newer: Bool, limit: Int) throws -> SQLiteInbox.Page {
        guard (1...120).contains(limit), boundaryRow?.threadID == thread || boundaryRow == nil else {
            throw InboxError.invalidPayload
        }
        let comparison = newer ? ">" : "<"
        let direction = newer ? "ASC" : "DESC"
        let boundary = boundaryRow == nil ? "" : " AND (stamp,tie,part,t.message)\(comparison)(?,?,?,?)"
        let query = try prepare("""
            SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
            WHERE t.thread=? AND t.visible=1\(boundary)
            ORDER BY stamp \(direction),tie \(direction),part \(direction),t.message \(direction) LIMIT ?
            """)
        try query.bind(thread, 1)
        if let row = boundaryRow {
            let fields = Self.sortFields(row)
            try query.bind(row.timestamp, 2); try query.bind(fields.0, 3)
            try query.bind(fields.1, 4); try query.bind(row.id, 5)
        }
        try query.bind(Int64(limit + 1), boundaryRow == nil ? 2 : 6)
        var rows: [ChatMessage] = []
        var more = false
        while try query.step() {
            if rows.count == limit { more = true; break }
            rows.append(try row(query, 0))
        }
        return .init(rows: newer ? rows : Array(rows.reversed()), hasOlder: more)
    }

    func indexRows(_ rows: [ChatMessage], recalled: Set<MessageKey>) throws {
        let query = try timelineInsert()
        for group in Dictionary(grouping: rows, by: \.threadID).values {
            let visible = Set(DemoStore.projectVisible(group, recalled: recalled).map(\.key))
            for row in group { try putIndex(row, visible: visible.contains(row.key), recalled: recalled.contains(row.serviceKey), into: query) }
        }
    }

    private func timelineInsert() throws -> Statement {
        try prepare("""
            INSERT INTO message_timeline(thread,message,service,stamp,tie,part,visible,local,pending)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(thread,message) DO UPDATE SET service=excluded.service, stamp=excluded.stamp,
            tie=excluded.tie, part=excluded.part, visible=excluded.visible, local=excluded.local,pending=excluded.pending
            """)
    }

    private func putIndex(_ row: ChatMessage, visible: Bool, recalled: Bool = false, into query: Statement) throws {
        let sort = Self.sortFields(row)
        var pending: Int64 = row.attachedVoice?.streamState == .pending ? 1 : 0
        if row.pendingCardPacket != nil { pending |= 2 }
        if row.delivery?.phase == .submitting { pending |= 4 }
        try query.bind(row.threadID, 1); try query.bind(row.id, 2)
        try query.bind(row.serviceKey.serverOrLocalID, 3); try query.bind(row.timestamp, 4)
        try query.bind(sort.0, 5); try query.bind(sort.1, 6)
        try query.bind(Int64(visible ? 1 : 0), 7); try query.bind(Int64(row.isLocal ? 1 : 0), 8)
        try query.bind(recalled ? 0 : pending, 9); try query.finish()
    }

    func updateTimeline(_ keys: Set<MessageKey>, recalled: Set<MessageKey>, updateSearch: Bool = false) throws {
        guard !keys.isEmpty else { return }
        let query = try prepare("""
            SELECT m.value FROM message_timeline t JOIN messages m USING(thread,message)
            WHERE t.thread=? AND t.service=?
            """)
        let update = try timelineInsert()
        let writer = updateSearch ? try MessageSearchWriter(db: self) : nil
        for key in keys {
            try query.bind(key.threadID, 1); try query.bind(key.serverOrLocalID, 2)
            var group: [ChatMessage] = []
            while try query.step() { group.append(try row(query, 0)) }
            try query.reset()
            let visible = Set(DemoStore.projectVisible(group, recalled: recalled).map(\.key))
            for row in group {
                let isVisible = visible.contains(row.key)
                try putIndex(row, visible: isVisible, recalled: recalled.contains(row.serviceKey), into: update)
                try writer?.set(row, include: isVisible && !recalled.contains(row.serviceKey))
            }
        }
    }

    private func quoteInsert() throws -> Statement {
        try prepare("""
            INSERT INTO message_quotes(thread,message,target) VALUES(?,?,?)
            ON CONFLICT(thread,message) DO UPDATE SET target=excluded.target
            """)
    }

    private func putQuote(_ row: ChatMessage, into query: Statement, erase: Statement? = nil) throws {
        if let target = row.quoteServerID {
            try query.bind(row.threadID, 1); try query.bind(row.id, 2); try query.bind(target, 3)
            try query.finish()
        } else if let erase {
            try erase.bind(row.threadID, 1); try erase.bind(row.id, 2); try erase.finish()
        }
    }

    func backfillQuoteIndex() throws {
        let rows = try prepare("SELECT value FROM messages ORDER BY position")
        let quotes = try quoteInsert()
        while try rows.step() {
            try Task.checkCancellation()
            try putQuote(row(rows, 0), into: quotes)
        }
    }

    func upsertChanges(_ rows: [ChatMessage]) throws -> Set<MessageKey> {
        let encoder = JSONEncoder()
        guard !rows.isEmpty else { return [] }
        let offset = try prepare("SELECT COALESCE(MAX(position),-1) FROM messages")
        guard try offset.step() else { throw InboxError.invalidSnapshot }
        var position = offset.int(0)
        try offset.reset()
        let query = try prepare("""
            INSERT INTO messages(thread,message,position,value) VALUES(?,?,?,?)
            ON CONFLICT(thread,message) DO UPDATE SET value=excluded.value
            """)
        let index = try timelineInsert()
        let quote = try quoteInsert()
        let erase = try prepare("DELETE FROM message_quotes WHERE thread=? AND message=?")
        var changed = Set<MessageKey>()
        for row in rows {
            guard position < Int64.max else { throw InboxError.overLimit }
            position += 1
            // Existing rows keep their positions. Use the true MAX again if
            // the operation updated an existing row rather than appended.
            try query.bind(row.threadID, 1); try query.bind(row.id, 2)
            try query.bind(position, 3); try query.bind(encoder.encode(row), 4)
            try query.finish()
            try putIndex(row, visible: false, into: index)
            try putQuote(row, into: quote, erase: erase)
            changed.insert(row.serviceKey)
            guard try offset.step() else { throw InboxError.invalidSnapshot }
            position = offset.int(0)
            try offset.reset()
        }
        return changed
    }

    @discardableResult
    func writeRows(_ rows: [ChatMessage], replacing previous: [ChatMessage], indexed: Bool = false, quotes: Bool = false, search: Bool = false) throws -> Set<MessageKey> {
        let encoder = JSONEncoder()
        guard !LocalMentionIndex.sharesRows(rows, previous) else { return [] }
        var affected = Set<MessageKey>()
        let timeline = indexed ? try timelineInsert() : nil
        let quote = quotes ? try quoteInsert() : nil
        let erase = quotes ? try prepare("DELETE FROM message_quotes WHERE thread=? AND message=?") : nil
        let writer = search ? try MessageSearchWriter(db: self) : nil
        // Keep existing position slots when updating/reordering a sparse history.
        // Appends must sort after the last physical slot, not after the row count.
        let maximum = try prepare("SELECT COALESCE(MAX(position),-1) FROM messages")
        guard try maximum.step() else { throw InboxError.invalidSnapshot }
        let last = maximum.int(0)
        try maximum.reset()
        var slots: [Int64] = []
        if last != Int64(previous.count) - 1 {
            let existing = try prepare("SELECT position FROM messages ORDER BY position")
            while try existing.step() { slots.append(existing.int(0)) }
            guard slots.count == previous.count else { throw InboxError.conflictingReplay }
        }
        func slot(_ offset: Int) throws -> Int64 {
            if slots.isEmpty { return Int64(offset) }
            if offset < slots.count { return slots[offset] }
            let (value, overflow) = last.addingReportingOverflow(Int64(offset - slots.count) + 1)
            guard !overflow else { throw InboxError.overLimit }
            return value
        }
        var old = [MessageKey: Int](minimumCapacity: previous.count)
        for (offset, row) in previous.enumerated() {
            old[row.key] = offset
        }
        let content = try prepare("""
            INSERT INTO messages(thread, message, position, value) VALUES(?, ?, ?, ?)
            ON CONFLICT(thread, message) DO UPDATE SET position=excluded.position, value=excluded.value
            """)
        let position = try prepare("UPDATE messages SET position=? WHERE thread=? AND message=?")
        for (offset, row) in rows.enumerated() {
            let prior = old.removeValue(forKey: row.key)
            if let before = prior, previous[before] == row {
                if before == offset { continue }
                try position.bind(slot(offset), 1)
                try position.bind(row.threadID, 2)
                try position.bind(row.id, 3)
                try position.finish()
            } else {
                try content.bind(row.threadID, 1)
                try content.bind(row.id, 2)
                try content.bind(slot(offset), 3)
                try content.bind(encoder.encode(row), 4)
                try content.finish()
                if let quote { try putQuote(row, into: quote, erase: erase) }
                if let timeline {
                    try putIndex(row, visible: false, into: timeline)
                    affected.insert(row.serviceKey)
                    if let prior { affected.insert(previous[prior].serviceKey) }
                }
            }
        }
        if !old.isEmpty {
            let remove = try prepare("DELETE FROM messages WHERE thread=? AND message=?")
            let removeIndex = indexed ? try prepare("DELETE FROM message_timeline WHERE thread=? AND message=?") : nil
            for (key, offset) in old {
                try writer?.remove(key)
                try remove.bind(key.threadID, 1)
                try remove.bind(key.serverOrLocalID, 2)
                try remove.finish()
                if let erase {
                    try erase.bind(key.threadID, 1); try erase.bind(key.serverOrLocalID, 2); try erase.finish()
                }
                if let removeIndex {
                    try removeIndex.bind(key.threadID, 1); try removeIndex.bind(key.serverOrLocalID, 2)
                    try removeIndex.finish()
                    affected.insert(previous[offset].serviceKey)
                }
            }
        }
        return affected
    }
}

/// Encode each scalar as an ASCII token and let FTS5 positions handle
/// substring phrases of any length, including one or two Han characters.
enum MessageSearchTokens {
    private static func normalized(_ input: String) -> String {
        input.precomposedStringWithCompatibilityMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func encode(_ input: String, limit: Int = .max) -> String {
        var result = ""
        var count = 0
        for scalar in normalized(input).unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint { continue }
            if count == limit { break }
            if count != 0 { result.append(" ") }
            result.append("u")
            result.append(String(scalar.value, radix: 36))
            count += 1
        }
        return result
    }

    static func fields(_ values: [String?]) -> String {
        var seen = Set<String>()
        return values.compactMap { $0 }.filter { seen.insert($0).inserted }
            .map { encode($0) }.filter { !$0.isEmpty }.joined(separator: " fieldboundary ")
    }

    static func phrase(_ input: String) -> String? {
        let tokens = encode(input, limit: 64)
        // Bind only a generated phrase: raw user punctuation never becomes
        // MATCH operators. The original query is rechecked on candidate rows.
        return tokens.isEmpty ? nil : "\"" + tokens + "\""
    }
}

private final class MessageSearchWriter {
    private let find: Statement
    private let insertID: Statement
    private let deleteID: Statement
    private let insertTokens: Statement
    private let deleteTokens: Statement

    init(db: Database) throws {
        find = try db.prepare("SELECT rowid FROM message_search_ids WHERE thread=? AND message=?")
        insertID = try db.prepare("INSERT INTO message_search_ids(thread,message) VALUES(?,?)")
        deleteID = try db.prepare("DELETE FROM message_search_ids WHERE rowid=?")
        insertTokens = try db.prepare("INSERT INTO message_search_fts(rowid,tokens) VALUES(?,?)")
        deleteTokens = try db.prepare("DELETE FROM message_search_fts WHERE rowid=?")
    }

    private func id(_ key: MessageKey) throws -> Int64? {
        try find.bind(key.threadID, 1); try find.bind(key.serverOrLocalID, 2)
        let result = try find.step() ? find.int(0) : nil
        try find.reset()
        return result
    }

    func remove(_ key: MessageKey) throws {
        guard let value = try id(key) else { return }
        try deleteTokens.bind(value, 1); try deleteTokens.finish()
        try deleteID.bind(value, 1); try deleteID.finish()
    }

    func removeThread(_ thread: String, in db: Database) throws {
        let query = try db.prepare("SELECT rowid FROM message_search_ids WHERE thread=?")
        try query.bind(thread, 1)
        var rowIDs: [Int64] = []
        while try query.step() {
            rowIDs.append(query.int(0))
        }
        for value in rowIDs {
            try deleteTokens.bind(value, 1); try deleteTokens.finish()
            try deleteID.bind(value, 1); try deleteID.finish()
        }
    }

    func set(_ row: ChatMessage, include: Bool) throws {
        guard include else { try remove(row.key); return }
        let tokens = MessageSearchTokens.fields(DemoStore.messageSearchFields(row, display: DemoStore.baseDisplayBody(row)))
        guard !tokens.isEmpty else { try remove(row.key); return }
        let value: Int64
        if let existing = try id(row.key) {
            value = existing
            try deleteTokens.bind(value, 1); try deleteTokens.finish()
        } else {
            try insertID.bind(row.threadID, 1); try insertID.bind(row.id, 2); try insertID.finish()
            guard let inserted = try id(row.key) else { throw InboxError.invalidSnapshot }
            value = inserted
        }
        try insertTokens.bind(value, 1); try insertTokens.bind(tokens, 2); try insertTokens.finish()
    }
}
