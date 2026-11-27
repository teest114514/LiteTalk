import Foundation
import SQLite3

private final class MirrorInboxDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum ChatMirrorComparisonChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--export-only") {
            try await checkExport()
            return
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("wcdb_sync.sqlite")
        try database(file, sql: """
            CREATE TABLE native_messages (
                thread_id TEXT NOT NULL, server_id TEXT NOT NULL, local_id INTEGER NOT NULL,
                db_shard TEXT NOT NULL, table_name TEXT NOT NULL, sender_id TEXT,
                message_type INTEGER NOT NULL, app_message_type INTEGER, body TEXT, media_meta TEXT,
                is_recalled INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, synced_at TEXT NOT NULL,
                PRIMARY KEY (thread_id, server_id)
            );
            INSERT INTO native_messages VALUES
                ('fixture_peer','1001',1,'a','b',NULL,1,NULL,' one ',NULL,0,100,''),
                ('fixture_peer','1002',2,'a','b',NULL,1,NULL,'other text',NULL,0,110,''),
                ('fixture_peer','1003',3,'a','b',NULL,3,NULL,'never retained media','secret metadata',0,120,''),
                ('fixture_peer','1004',4,'a','b',NULL,1,NULL,'not imported desktop text',NULL,0,130,''),
                ('fixture_peer','1005',5,'a','b',NULL,1,NULL,'recalled secret',NULL,1,140,''),
                ('different_peer','1004',6,'a','b',NULL,1,NULL,'foreign',NULL,0,141,''),
                ('fixture_peer','1008',7,'a','b',NULL,1,NULL,'next day',NULL,0,86400,'');
            WITH RECURSIVE fixture(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM fixture WHERE n<40)
            INSERT INTO native_messages
            SELECT 'fixture_peer', cast(3000+n AS TEXT), 100+n, 'a', 'b', NULL, 1, NULL, 'paged text',
                   NULL, 0, CASE WHEN n<=20 THEN 172800 ELSE 259200 END + n*60, ''
            FROM fixture;
            """)
        let bytes = try Data(contentsOf: file)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = Date(timeIntervalSince1970: 100)
        let nextDay = day.addingTimeInterval(86400)
        let window = ChatMirrorComparison.Window(start: day, through: day, calendar: calendar)!
        let tomorrow = ChatMirrorComparison.Window(start: nextDay, through: nextDay, calendar: calendar)!
        precondition(ChatMirrorComparison.Window(start: nextDay, through: day, calendar: calendar) == nil)
        let mirror = try ChatMirrorComparison.read(file, thread: "fixture_peer", window: window)
        let next = try ChatMirrorComparison.read(file, thread: "fixture_peer", window: tomorrow)
        precondition(next.rows.map(\.id) == ["1008"])
        precondition(Set(mirror.rows.map(\.id)) == ["1001", "1002", "1003", "1004", "1005"])
        precondition(mirror.rows.first(where: { $0.id == "1003" })?.digest == nil)
        precondition(mirror.rows.first(where: { $0.id == "1005" })?.digest == nil)
        let scope: Set<String> = ["fixture_peer", "different_peer", "missing_peer", "FIXTURE_PEER"]
        let combined = try ChatMirrorComparison.readBatch(file, threads: scope, window: window)
        precondition(combined.requested == scope && combined.rowCount == 6)
        precondition(Set(combined.slices.keys) == ["fixture_peer", "different_peer"])
        precondition(combined.slices["fixture_peer"]?.rows.count == 5)
        precondition(combined.slices["different_peer"]?.rows.map(\.id) == ["1004"])
        let limited = try ChatMirrorComparison.readBatch(file, threads: scope, window: tomorrow)
        precondition(limited.rowCount == 1 && limited.slices["fixture_peer"]?.rows.map(\.id) == ["1008"])
        precondition((try? ChatMirrorComparison.readBatch(file, threads: [])) == nil)
        let tooMany = Set((1...17).map { "fixture_\($0)" })
        precondition((try? ChatMirrorComparison.readBatch(file, threads: tooMany)) == nil)

        let large = base.appendingPathComponent("large.sqlite")
        try database(large, sql: """
            CREATE TABLE native_messages (
              thread_id TEXT NOT NULL, server_id TEXT NOT NULL, created_at INTEGER NOT NULL,
              is_recalled INTEGER NOT NULL, message_type INTEGER NOT NULL, body TEXT,
              PRIMARY KEY (thread_id, server_id)
            ) WITHOUT ROWID;
            WITH RECURSIVE fixture(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM fixture WHERE n<2501),
              threads(id) AS (VALUES ('left_peer'), ('right_peer'))
            INSERT INTO native_messages SELECT id, cast(n AS TEXT), 100, 0, 1, 'fixture text'
              FROM fixture CROSS JOIN threads;
            """)
        let withinCap = try ChatMirrorComparison.readBatch(large, threads: ["left_peer", "unused"])
        precondition(withinCap.rowCount == 2501)
        do {
            _ = try ChatMirrorComparison.readBatch(large, threads: ["left_peer", "right_peer"])
            preconditionFailure("the row budget must be shared across the selection")
        } catch let error as ChatMirrorComparison.Issue {
            precondition(error == .overLimit)
        }
        precondition((try? ChatMirrorComparison.read(file, thread: "FIXTURE_PEER")) == nil)
        let symlink = base.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        precondition((try? ChatMirrorComparison.read(symlink, thread: "fixture_peer")) == nil)
        var walHeader = bytes
        walHeader[18] = 2
        walHeader[19] = 2
        precondition((try? ChatMirrorComparison.read(&walHeader, thread: "fixture_peer")) == nil)
        let view = base.appendingPathComponent("view.sqlite")
        try database(view, sql: "CREATE TABLE records (id TEXT); CREATE VIEW native_messages AS SELECT id FROM records;")
        precondition((try? ChatMirrorComparison.read(view, thread: "fixture_peer")) == nil)

        let account = "fixture_owner", thread = "fixture_peer", disk = MirrorInboxDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        func row(_ id: String, _ body: String, _ seconds: Double) -> ChatMessage {
            .init(id: id, threadID: thread, body: body, outgoing: false, timestamp: seconds)
        }
        var picture = row("1003", "图片", 120)
        picture.attachedImage = .init(variants: [], protectedPacket: nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                row("1001", "one", 100), row("1002", "different", 110), picture,
                row("1005", "original", 140), row("1006", "phone only", 135), row("1007", "outside window", 150)
            ], deferred: [])
        }
        precondition(store.history(thread).count == 6, "the synthetic phone inbox was not committed")
        let before = disk.bytes
        let output = ChatMirrorComparison.compare(mirror, thread: thread, store: store)!
        let result = Dictionary(uniqueKeysWithValues: output.findings.map { ($0.id, $0.difference) })
        precondition(result == ["1001": .sameText, "1002": .different, "1003": .seenBoth,
                                "1004": .mirrorOnly, "1005": .recallDifference, "1006": .phoneOnly])
        precondition(output.findings.first { $0.id == "1005" }?.origin == nil)
        precondition(output.findings.first { $0.id == "1004" }?.origin == nil && disk.bytes == before)
        func detail(_ id: String) -> ChatMirrorComparison.Detail? {
            ChatMirrorComparison.detail(id, slice: mirror, thread: thread, store: store)
        }
        precondition(detail("1002")?.phone == "different" && detail("1002")?.mirror == "other text")
        precondition(detail("1004")?.phone == nil && detail("1004")?.mirror == "not imported desktop text")
        precondition(detail("1003")?.phone == nil && detail("1003")?.mirror == nil)
        precondition(detail("1005")?.hidesRecalledContent == true && detail("1005")?.mirror == nil && detail("1005")?.phone == nil)
        precondition(detail("1007") == nil)

        func timeline(_ findings: [ChatMirrorComparison.Finding], slice: ChatMirrorComparison.Slice = mirror,
                      page: Int = 0) -> ChatMirrorComparison.TimelinePage {
            ChatMirrorComparison.timelinePage(findings, index: page, slice: slice, thread: thread,
                                              store: store, calendar: calendar)!
        }
        let today = timeline(output.findings)
        precondition(today.total == 1 && today.index == 0 && today.days.count == 1)
        let cards = Dictionary(uniqueKeysWithValues: today.days[0].entries.map { ($0.id, $0) })
        precondition(today.days[0].entries.map(\.id) == ["1001", "1002", "1003", "1004", "1006", "1005"])
        precondition(cards["1001"]?.sameText == true)
        precondition(cards["1002"]?.phone == "different" && cards["1002"]?.mirror == "other text")
        precondition(cards["1003"]?.phone == nil && cards["1003"]?.mirror == nil)
        precondition(cards["1004"]?.phone == nil && cards["1004"]?.mirror == "not imported desktop text")
        precondition(cards["1004"]?.finding.origin == nil)
        precondition(cards["1005"]?.hidesRecalledContent == true && cards["1005"]?.mirror == nil && cards["1005"]?.phone == nil)
        let full = try ChatMirrorComparison.read(file, thread: thread)
        let all = ChatMirrorComparison.compare(full, thread: thread, store: store)!
        let newest = timeline(all.findings, slice: full, page: -1)
        precondition(newest.index == 0 && newest.total == 2 && newest.days.map { $0.entries.count } == [20, 20])
        precondition(newest.days.flatMap(\.entries).map(\.id) == (3001...3040).map { String($0) })
        let older = timeline(all.findings, slice: full, page: 10)
        precondition(older.index == 1 && older.days.count == 2)
        precondition(older.days.flatMap(\.entries).map(\.id) ==
            ["1001", "1002", "1003", "1004", "1006", "1005", "1007", "1008"])
        precondition(ChatMirrorComparison.timelinePage(output.findings, index: 0, slice: mirror,
                                                        thread: "different_peer", store: store) == nil)
        precondition(disk.bytes == before)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [],
                  recalls: [.init(threadID: thread, serverOrLocalID: "1002")])
        }
        precondition(detail("1002")?.hidesRecalledContent == true && detail("1002")?.mirror == nil)
        // Even findings computed before the recall must not reveal excerpts.
        let hidden = timeline(output.findings).days.flatMap(\.entries).first { $0.id == "1002" }
        precondition(hidden?.hidesRecalledContent == true && hidden?.phone == nil && hidden?.mirror == nil)
        let after = try Data(contentsOf: file)
        precondition(after == bytes)
        precondition(ChatMirrorComparison.compare(mirror, thread: "different_peer", store: store) == nil)
        let sealedForAnother = DemoStore(liveAccount: "other_owner", disk: disk)
        precondition(ChatMirrorComparison.compare(mirror, thread: thread, store: sealedForAnother) == nil)
        precondition(ChatMirrorComparison.timelinePage(output.findings, index: 0, slice: mirror,
                                                        thread: thread, store: sealedForAnother) == nil)
        print("Mirror comparison checks passed: multi-chat scope and shared limits, exact rows, chronological pages and recall hiding.")
    }

    private static func checkExport() async throws {
        let disk = MirrorInboxDisk()
        let account = "private_fixture_owner", peer = "selected_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        func row(_ id: String, _ body: String, _ time: Double, peer: String = "selected_peer") -> ChatMessage {
            .init(id: id, threadID: peer, body: body, outgoing: false, timestamp: time)
        }
        let plaintext = row("51", "authorized plaintext", 100)
        let file = ChatMessage(id: "52", threadID: peer, body: "文件", outgoing: false, timestamp: 101,
                               attachedFile: .init(name: "private_filename.bin", byteCount: 24,
                                                   protectedPacket: Data("invisible attachment".utf8)))
        let recalled = row("53", "text that will be recalled", 102)
        let quote = ChatMessage(id: "54", threadID: peer, body: "unexported quote", outgoing: false, timestamp: 103,
                                quoteServerID: plaintext.id)
        let nextDay = row("55", "outside this date", 86401)
        // A server ID can exist in two different conversations. The exact
        // (conversation, ID) pair scopes both the snapshot and recall fence.
        let other = row("51", "outside this conversation", 104, peer: "other_peer")
        let excluded = row("57", "unselected third conversation", 105, peer: "excluded_peer")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [plaintext, file, recalled, quote, nextDay, other, excluded], deferred: [])
        }
        let pending = store.enqueueText("pending outbox text", to: peer)!
        precondition(pending.serverOrLocalID.hasPrefix("local-"))
        precondition(store.setLocalRecallHistory(enabled: true))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = Date(timeIntervalSince1970: 100)
        let window = ChatMirrorComparison.Window(start: day, through: day, calendar: calendar)!
        let oldReview = try ChatMirrorComparison.prepareExport(thread: peer, window: window,
                                                                includesPlainText: true, store: store)
        precondition(oldReview.count == 4 && oldReview.textCount == 2)
        precondition(ChatMirrorComparison.remainsExportable(oldReview, store: store))
        let selected: Set<String> = [peer, other.threadID]
        let oldBatch = try ChatMirrorComparison.prepareExport(threads: selected, window: window,
                                                               includesPlainText: true, store: store)
        precondition(oldBatch.threads == selected && oldBatch.threadCounts == [peer: 4, other.threadID: 1])
        precondition(oldBatch.count == 5 && oldBatch.textCount == 3 &&
                     ChatMirrorComparison.remainsExportable(oldBatch, store: store))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [recalled.key])
        }
        precondition(store.localRecallSnapshot(recalled.key)?.text == recalled.body)
        precondition(!ChatMirrorComparison.remainsExportable(oldReview, store: store))
        precondition(!ChatMirrorComparison.remainsExportable(oldBatch, store: store))
        let stable = disk.bytes, unread = store.unreadCount
        let strict = try ChatMirrorComparison.prepareExport(thread: peer, window: window,
                                                            includesPlainText: false, store: store)
        let full = try ChatMirrorComparison.prepareExport(thread: peer, window: window,
                                                          includesPlainText: true, store: store)
        precondition(strict.count == 4 && strict.textCount == 0 && strict.recallCount == 1)
        precondition(full.count == 4 && full.textCount == 1 && full.recallCount == 1)

        var binary = try ChatMirrorComparison.encodeExport(full)
        precondition(binary.count <= ChatMirrorComparison.maximumExportBytes)
        for value in [account, file.attachedFile!.name, "invisible attachment", recalled.body, quote.body,
                      other.body, nextDay.body, "pending outbox text"] {
            precondition(binary.range(of: Data(value.utf8)) == nil)
        }
        precondition(binary.range(of: Data(plaintext.body.utf8)) != nil)
        let slice = try ChatMirrorComparison.read(&binary, thread: peer, window: window)
        let match = ChatMirrorComparison.compare(slice, thread: peer, store: store)!
        let results = Dictionary(uniqueKeysWithValues: match.findings.map { ($0.id, $0.difference) })
        precondition(results == ["51": .sameText, "52": .seenBoth, "53": .recalled, "54": .seenBoth])
        precondition((try? ChatMirrorComparison.read(&binary, thread: other.threadID)) == nil)

        let metadata = try ChatMirrorComparison.encodeExport(strict)
        precondition(metadata.range(of: Data(plaintext.body.utf8)) == nil)
        let staged = try await VerifiedStagedCopy.stage(metadata, name: "XiaoeMei-Mirror.sqlite",
                                                       maximum: ChatMirrorComparison.maximumExportBytes)
        precondition(staged.ready)
        let metadataSlice = try ChatMirrorComparison.read(staged.url, thread: peer)
        precondition(metadataSlice.rows.count == 4 && metadataSlice.rows.allSatisfy { $0.digest == nil })
        precondition(disk.bytes == stable && store.unreadCount == unread)
        let wrong = DemoStore(liveAccount: "wrong_owner", disk: disk)
        precondition(!ChatMirrorComparison.remainsExportable(full, store: wrong))

        let batch = try ChatMirrorComparison.prepareExport(threads: selected, window: window,
                                                            includesPlainText: false, store: store)
        precondition(batch.threadCounts == oldBatch.threadCounts && batch.textCount == 0 && batch.recallCount == 1)
        precondition((try? ChatMirrorComparison.prepareExport(threads: selected.union(["unknown_peer"]),
                                                              window: window, includesPlainText: true, store: store)) == nil)
        precondition(!ChatMirrorComparison.remainsExportable(batch, store: wrong))
        var copy = try ChatMirrorComparison.encodeExport(batch)
        for text in [account, plaintext.body, file.attachedFile!.name, "invisible attachment",
                     recalled.body, quote.body, nextDay.body, other.body, excluded.threadID, excluded.body,
                     "pending outbox text"] {
            precondition(copy.range(of: Data(text.utf8)) == nil)
        }
        let combined = try ChatMirrorComparison.readBatch(&copy, threads: selected.union([excluded.threadID]), window: window)
        precondition(combined.rowCount == 5 && Set(combined.slices.keys) == selected)
        precondition(combined.slices[peer]?.rows.contains { $0.id == plaintext.id && !$0.recalled } == true)
        precondition(combined.slices[other.threadID]?.rows.map(\.id) == [other.id])
        precondition(disk.bytes == stable && store.unreadCount == unread)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], contactRemovals: [other.threadID])
        }
        precondition(!ChatMirrorComparison.remainsExportable(batch, store: store))
        precondition(ChatMirrorComparison.remainsExportable(full, store: store))
        print("Mirror export checks passed: multi-chat scope, exact IDs per chat, metadata defaults, read-back and recall/access revocation.")
    }

    private static func database(_ url: URL, sql: String) throws {
        var db: OpaquePointer?
        let status = sqlite3_open(url.path, &db)
        defer { if let db { sqlite3_close(db) } }
        guard status == SQLITE_OK, let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
