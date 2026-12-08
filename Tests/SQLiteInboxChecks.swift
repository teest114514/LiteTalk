import Foundation
import SQLite3

@main
private enum SQLiteInboxChecks {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--send-after-deletion" {
            try await sendAfterDeletion()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--payment-status" {
            try await paymentStatus()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--local-records" {
            try await localRecords()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--call-journal" {
            try await callJournal()
            return
        }
        if CommandLine.arguments.count == 3 {
            try await benchmark(CommandLine.arguments[1], at: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        let account = "sqlite_inbox_fixture"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = DiskInbox(url: root.appendingPathComponent("account-inbox-v1.json"), liveCheckpoint: true)
        let pageLimit = TestPageLimit()
        let db = SQLiteInbox(legacy: legacy, testPageLimit: { pageLimit.value })
        let last = InboxSnapshot.maxMessages
        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [7, 11, 255]
        snapshot.messages = (1...last).map { row($0) }
        snapshot.pinned = ["fixture_peer"]
        snapshot.unread = ["fixture_peer": 1]
        snapshot.unreadMessageKeys = [row(last).key]
        try legacy.save(JSONEncoder().encode(snapshot))
        let originalFile = try Data(contentsOf: legacy.url)

        var permittedCalls = 0
        let cancelled = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) {
            permittedCalls += 1
            return permittedCalls == 1
        }
        precondition(cancelled == nil && !FileManager.default.fileExists(atPath: db.url.path))
        pageLimit.set(1)
        let migrationNoSpace = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        pageLimit.set(nil)
        precondition(!migrationNoSpace.hasOpenLiveInbox && migrationNoSpace.storageSpaceShortage)
        let afterFailedMigration = try db.load(account: account)
        precondition(afterFailedMigration.generation == nil && afterFailedMigration.snapshot == snapshot)
        let rolledBackSource = try Data(contentsOf: legacy.url)
        precondition(rolledBackSource == originalFile)

        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let migrated = try db.load(account: account)
        precondition(store.hasOpenLiveInbox && migrated.snapshot == snapshot && migrated.generation == 1)
        let recent = try store.timelinePage("fixture_peer")
        precondition(recent.hasOlder && recent.rows == Array(snapshot.messages.suffix(60)))
        let earlier = try store.timelinePage("fixture_peer", before: recent.rows.first)
        precondition(earlier.rows == Array(snapshot.messages[(last - 120)..<(last - 60)]))
        precondition(store.conversationListing("", categories: []).latest["fixture_peer"]?.id == String(last))
        precondition(!store.snapshot.didReadDeferredMessages)
        let allocated = db.footprint()
        precondition(!allocated.partial && allocated.fileCount >= 2 && allocated.allocatedBytes > 0)
        precondition(db.retainedLegacyFootprint()?.logicalBytes == Int64(originalFile.count))

        // This trigger catches an accidental rewrite of an untouched row. No
        // trigger interferes with inserting the next message or the cursor.
        try sql(db.url, """
            CREATE TRIGGER reject_old_row_update BEFORE UPDATE ON messages WHEN OLD.message='1'
            BEGIN SELECT RAISE(ABORT, 'untouched message was rewritten'); END;
            """)
        var didCommit = false
        await store.refreshLive(authorized: { true }, didCommit: { didCommit = true }) { cursor in
            precondition(cursor == snapshot.cursor)
            return .init(cursor: [8], hasMore: false, messages: [row(last + 1)], deferred: [])
        }
        precondition(!store.snapshot.didReadDeferredMessages)
        let advanced = try db.load(account: account)
        precondition(didCommit && advanced.generation == 2)
        precondition(advanced.snapshot == store.snapshot && store.snapshot.cursor == [8])
        precondition(store.snapshot.messages.count == last + 1 && store.snapshot.messages.first == row(1))

        // Force a failure only after row statements have run: no visible
        // partial row/cursor changes, including across a new connection.
        try sql(db.url, """
            CREATE TRIGGER reject_state_update BEFORE UPDATE ON inbox_state
            BEGIN SELECT RAISE(ABORT, 'failed cursor write'); END;
            """)
        didCommit = false
        await store.refreshLive(authorized: { true }, didCommit: { didCommit = true }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [9], hasMore: false, messages: [row(last + 2)], deferred: [])
        }
        let afterFailure = try db.load(account: account)
        precondition(!didCommit && store.snapshot == advanced.snapshot && afterFailure.snapshot == advanced.snapshot)
        precondition(afterFailure.generation == advanced.generation)
        try sql(db.url, "DROP TRIGGER reject_state_update")

        // A per-connection SQLite page budget intentionally induces SQLITE_FULL
        // without filling the developer machine's filesystem.
        pageLimit.set(1)
        await store.refreshLive(authorized: { true }, didCommit: { didCommit = true }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [9], hasMore: false,
                         messages: [row(last + 2, body: String(repeating: "x", count: 256 * 1024))], deferred: [])
        }
        pageLimit.set(nil)
        let afterFull = try db.load(account: account)
        precondition(!didCommit && store.storageSpaceShortage && store.status == .storageLimit)
        precondition(afterFull.snapshot == advanced.snapshot && afterFull.generation == advanced.generation)

        await store.refreshLive(authorized: { true }, didCommit: { didCommit = true }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [9], hasMore: false, messages: [row(last + 2)], deferred: [])
        }
        let reopened = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(didCommit && !store.storageSpaceShortage && reopened.snapshot == store.snapshot)
        precondition(reopened.snapshot.cursor == [9] && reopened.snapshot.messages.count == last + 2)
        do {
            _ = try db.save(advanced.snapshot!, replacing: advanced.snapshot!, generation: advanced.generation!)
            preconditionFailure("stale writer advanced SQLite")
        } catch InboxError.conflictingReplay {}
        let retained = try Data(contentsOf: legacy.url)
        precondition(retained == originalFile)

        do {
            _ = try db.load(account: "wrong_account")
            preconditionFailure("opened another account's SQLite rows")
        } catch InboxError.invalidSnapshot {}
        try sql(db.url, "PRAGMA user_version=99")
        do {
            _ = try db.load(account: account)
            preconditionFailure("unsupported database fell back to the older legacy cursor")
        } catch InboxError.invalidSnapshot {}
        // Simulate losing the whole SQLite directory while the old JSON
        // and independent migration marker survive.
        try FileManager.default.removeItem(at: db.directory)
        do {
            _ = try db.load(account: account)
            preconditionFailure("missing migrated database reopened stale legacy history")
        } catch InboxError.missingDatabase {}
        let missing = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(!missing.hasOpenLiveInbox && missing.storageDatabaseMissing)
        precondition(!FileManager.default.fileExists(atPath: db.directory.path))
        let preservedSource = try Data(contentsOf: legacy.url)
        precondition(preservedSource == originalFile)
        try await sendAfterDeletion()
        try await echoDedupe(at: root)
        try await scrollReads(at: root)
        try await firstReadDuringSync(at: root)
        try await scopedSyncAndSearch(at: root)
        try await fullTextSearch(at: root)
        print("SQLite inbox: indexed paging and echo dedupe, migration, per-row writes, >24,000 rows, transaction rollback, SQLITE_FULL, retry, missing database and account/generation isolation passed.")
    }

    @MainActor
    private static func sendAfterDeletion() async throws {
        let account = "send_fixture", peer = "fixture_peer", removed = "removed_peer"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = DiskInbox(url: root.appendingPathComponent("inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        let first = row(1), last = row(3)
        let other = ChatMessage(id: "4", threadID: "other_peer", body: "fixture", outgoing: false, timestamp: 4)
        let middle = ChatMessage(id: "2", threadID: removed, body: "fixture", outgoing: false, timestamp: 2)
        var seed = InboxSnapshot(account: account)
        seed.messages = [first, middle, last, other]
        try legacy.save(JSONEncoder().encode(seed))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        try store.commitConversationDeletion(thread: removed, removedKeys: [middle.key])
        let input = ConversationComposerDraft(text: "你好", quote: nil, mentions: [], mentionEveryone: false)
        guard case .saved(let draft?) = store.writeComposerDraft(input, in: peer, expectedRevision: nil),
              let queued = store.enqueueText(input.text, to: peer, consuming: .editor(expectedRevision: draft.revision))
        else { preconditionFailure("a valid draft must queue after a scoped deletion") }
        precondition(store.enqueueText(input.text, to: peer, consuming: .editor(expectedRevision: draft.revision)) == nil)
        guard let otherQueued = store.enqueueText("你好", to: other.threadID) else {
            preconditionFailure("deletion in another thread must not block sending")
        }
        let saved = try db.load(account: account).snapshot!
        precondition(saved.messages.map(\.key) == [first.key, last.key, other.key, queued, otherQueued] &&
                     saved.messages.suffix(2).allSatisfy { $0.delivery?.phase == .queued } &&
                     saved.composerDrafts?[peer] == nil)
        // Reject ambiguous ordering even though legitimate gaps are accepted.
        try sql(db.url, "UPDATE messages SET position=0 WHERE message='3'")
        do {
            _ = try db.load(account: account)
            preconditionFailure("duplicate position accepted")
        } catch InboxError.invalidSnapshot {}
        print("SQLite send after deletion: two threads queued once each, draft consumed, survivors ordered, duplicate positions rejected.")
    }

    @MainActor
    private static func paymentStatus() async throws {
        let account = "payment_fixture"
        let peer = "fixture_peer"
        let other = "other_peer"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = DiskInbox(url: root.appendingPathComponent("payment.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let transfer = String(repeating: "a", count: 64)
        let packet = String(repeating: "b", count: 64)
        let body = "转账消息\n原消息状态：等待收款"
        let original = ChatMessage(id: "41", threadID: peer, body: body, outgoing: false, timestamp: 100,
                                   applicationMessage: .init(subtype: 2000, placeholder: false, paymentKey: transfer))
        let unrelated = ChatMessage(id: "41", threadID: other, body: body, outgoing: false, timestamp: 100,
                                    applicationMessage: .init(subtype: 2000, placeholder: false, paymentKey: transfer))
        func update(_ thread: String, _ key: String, _ id: String, _ stamp: UInt32, _ status: UInt8,
                    receive: UInt8? = nil) -> PaymentUpdate {
            .init(thread: thread, key: key, sourceID: id, sequence: nil, stamp: stamp,
                  kind: receive == nil ? .transfer : .redPacket, status: status, receive: receive)
        }
        func receive(_ target: DemoStore, _ cursor: UInt8, _ rows: [ChatMessage] = [],
                     _ updates: [PaymentUpdate] = []) async {
            await target.refreshLive(authorized: { true }) { _ in
                .init(cursor: [cursor], hasMore: false, messages: rows, deferred: [], paymentUpdates: updates)
            }
        }
        func stored(_ target: DemoStore, _ thread: String, _ id: String) throws -> ChatMessage {
            try target.timelinePage(thread).rows.first { $0.id == id }!
        }
        await receive(store, 1, [original, unrelated])
        precondition(store.snapshot.cursor == [1])
        // Update an already-persisted payment with no incoming message row.
        await receive(store, 2, [], [update(peer, transfer, "42", 110, 2)])
        let expired = try stored(store, peer, "41")
        let foreign = try stored(store, other, "41")
        precondition(expired.body == body && store.displayBody(expired) == "转账消息\n同步状态：已过期")
        precondition(foreign.applicationMessage?.paymentState == nil)
        precondition(store.snapshot.unread[peer] == 1 && !store.snapshot.didReadDeferredMessages)
        // A status arriving before its record is retained across reopening.
        await receive(store, 3, [], [update(peer, packet, "52", 130, 5, receive: 2)])
        let reopened = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let red = ChatMessage(id: "51", threadID: peer, body: "红包消息", outgoing: false, timestamp: 120,
                              applicationMessage: .init(subtype: 2001, placeholder: false, paymentKey: packet))
        await receive(reopened, 4, [original, red], [update(peer, transfer, "40", 90, 4)])
        let replayed = try stored(reopened, peer, "41")
        let received = try stored(reopened, peer, "51")
        precondition(reopened.snapshot.cursor == [4] && replayed == expired)
        precondition(reopened.displayBody(received) == "红包消息\n同步状态：已领取")
        precondition(reopened.snapshot.unread[peer] == 2)
        // Failure writing the sync cursor leaves both summary and old cursor unchanged.
        try sql(db.url, """
            CREATE TRIGGER reject_payment_state_before_publish BEFORE UPDATE ON inbox_state
            BEGIN SELECT RAISE(ABORT, 'payment fixture fails state publish'); END;
            """)
        await receive(reopened, 5, [], [update(peer, transfer, "53", 140, 3)])
        let afterFailure = try stored(reopened, peer, "41")
        precondition(reopened.snapshot.cursor == [4] && afterFailure == expired)
        try sql(db.url, "DROP TRIGGER reject_payment_state_before_publish")
        await receive(reopened, 5, [], [update(peer, transfer, "53", 140, 3)])
        let settled = try stored(reopened, peer, "41")
        precondition(reopened.displayBody(settled) == "转账消息\n同步状态：已收款")
        print("Payment status checks passed: account/thread scope, out-of-order replay, unread preservation, SQLite atomicity and reopening.")
    }

    @MainActor
    private static func callJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = "isolated-call-owner"
        let file = DiskInbox(url: root.appendingPathComponent("inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: file)
        let legacy = DiskInbox(url: root.appendingPathComponent("call-actions-v1.json"))
        let old = CallDeclineJournal(account: account, disk: legacy)
        let id = String(repeating: "a", count: 64)
        let next = String(repeating: "b", count: 64)
        let reserved = try old.reserve(id, now: 100, trackOutcome: true)
        precondition(reserved)
        try old.recordTerminal(.endRequested, for: id, now: 101)
        let saved = try legacy.load()
        let store = await DemoStore.openLiveInbox(account: account, disk: file, sqlite: db) { true }!
        precondition(store.hasOpenLiveInbox)
        let current = CallDeclineJournal(account: account, disk: legacy, database: db)
        let duplicate = try current.reserve(id, now: 102)
        let terminal = try current.interruptedTerminal(now: 102)
        precondition(!duplicate && terminal == .endRequested)
        try sql(db.url, """
            CREATE TRIGGER reject_call_reservation BEFORE INSERT ON local_records WHEN NEW.collection='callActions'
            BEGIN SELECT RAISE(ABORT,'fixture write failure'); END;
            """)
        do {
            _ = try current.reserve(next, now: 103)
            preconditionFailure("failed reservation must not grant admission")
        } catch InboxError.invalidSnapshot {}
        try sql(db.url, "DROP TRIGGER reject_call_reservation")
        let fresh = try current.reserve(next, now: 104)
        let reopened = CallDeclineJournal(account: account, disk: legacy, database: db)
        let rejected = try reopened.reserve(next, now: 105)
        precondition(fresh && !rejected)
        try reopened.recordTerminal(.init(action: .cancel, evidence: .confirmed), for: id, now: 106)
        try reopened.recordTerminal(.init(action: .cancel, evidence: .unconfirmed), for: id, now: 107)
        let confirmed = try reopened.terminalReceipt(for: id, now: 107)
        precondition(confirmed?.evidence == .confirmed)
        try reopened.record(.settled, for: id, now: 108)
        let cleared = try reopened.hasUnconfirmed(now: 109)
        let stillReserved = try reopened.reserve(id, now: 109)
        precondition(!cleared && !stillReserved)
        let expired = try reopened.reserve(id, now: 409)
        let unchanged = try legacy.load()
        precondition(expired && unchanged == saved)
        do {
            _ = try CallDeclineJournal(account: "other-account", disk: legacy, database: db).reserve(next, now: 500)
            preconditionFailure("foreign account must not get admission")
        } catch InboxError.invalidSnapshot {}
        print("SQLite call journal migration and deduplication checks passed")
    }

    @MainActor
    private static func localRecords() async throws {
        let account = "fixture_owner"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = DiskInbox(url: root.appendingPathComponent("account-inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [7]
        snapshot.messages = (1...70).map { row($0) }
        try legacy.save(JSONEncoder().encode(snapshot))
        let friendFile = DiskInbox(url: root.appendingPathComponent("friends.json"))
        let stickerFile = DiskInbox(url: root.appendingPathComponent("stickers.json"))
        let positionsFile = DiskInbox(url: root.appendingPathComponent("account-inbox.reading-positions-v1.json"))
        var positions = try ConversationReadingPositions.load(account: account, from: positionsFile)
        let saved = row(62).key
        positions.remember(saved, for: saved.threadID)
        try positions.save(to: positionsFile)
        let friends = try FriendRequestJournal(account: account, disk: friendFile)
        let firstRequest = try friends.begin(peer: "fixture_friend")
        try friends.finish(firstRequest, outcome: .needsReview)
        let oldFriends = try friendFile.load()
        let oldStickers = try StickerLibraryJournal(account: account, disk: stickerFile)
        let edit = StickerLibraryEdit.save(String(repeating: "a", count: 32))
        let original = try oldStickers.begin(edit, reviewedOperation: UUID().uuidString.lowercased())
        let oldStickerBytes = try stickerFile.load()

        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let recent = try store.timelinePage(saved.threadID)
        precondition(recent.rows.count == 60 && recent.hasOlder)
        precondition(store.conversationReadingAnchor(in: saved.threadID, history: recent.rows) == saved)
        let newer = row(64).key
        store.rememberConversationReadingAnchor(newer, in: newer.threadID)
        precondition(store.conversationReadingAnchor(in: newer.threadID, history: recent.rows) == newer)
        store.rememberConversationReadingAnchor(nil, in: newer.threadID)
        precondition(store.conversationReadingAnchor(in: newer.threadID, history: recent.rows) == nil)
        precondition(!store.snapshot.didReadDeferredMessages)

        // Failure must leave neither rows nor marker: retry imports the original fence.
        try sql(db.url, "CREATE TRIGGER reject_local_import BEFORE INSERT ON local_records WHEN NEW.collection='friendRequests' BEGIN SELECT RAISE(ABORT, 'fixture'); END")
        do { _ = try FriendRequestJournal(account: account, disk: friendFile, database: db); preconditionFailure("bad import committed") }
        catch InboxError.invalidSnapshot {}
        let absent = try db.localRecords(account, .friendRequests)
        let stillOld = try friendFile.load()
        precondition(absent == nil && stillOld == oldFriends)
        try sql(db.url, "DROP TRIGGER reject_local_import")
        let friendDB = try FriendRequestJournal(account: account, disk: friendFile, database: db)
        precondition(friendDB.record(for: firstRequest.peer)?.outcome == .needsReview)
        do { _ = try friendDB.begin(peer: firstRequest.peer); preconditionFailure("repeat submitted") }
        catch FriendIssue.unavailable {}
        let stale = try FriendRequestJournal(account: account, disk: friendFile, database: db)
        let next = try friendDB.begin(peer: "fixture_another")
        do { _ = try stale.begin(peer: "fixture_stale"); preconditionFailure("stale writer accepted") }
        catch InboxError.conflictingReplay {}
        try friendDB.finish(next, outcome: .notSubmitted)

        let stickers = try StickerLibraryJournal(account: account, disk: stickerFile, database: db)
        precondition(stickers.hasPending(edit) && stickers.reviewedReceipt(original.operation)?.outcome == .needsReview)
        try stickers.finish(original, with: .notSubmitted)
        let reopened = try StickerLibraryJournal(account: account, disk: stickerFile, database: db)
        precondition(!reopened.hasPending(edit) && reopened.reviewedReceipt(original.operation)?.outcome == .notSubmitted)
        let unchangedStickers = try stickerFile.load()
        let unchangedFriends = try friendFile.load()
        precondition(unchangedStickers == oldStickerBytes && unchangedFriends == oldFriends)
        do { _ = try db.localRecords("different_owner", .stickerActions); preconditionFailure("foreign account loaded") }
        catch InboxError.invalidSnapshot {}
        let result = try db.load(account: account, light: true)
        precondition(result.snapshot?.cursor == snapshot.cursor && result.generation == 1)
        // The old JSON cannot resurrect an already cleared position.
        let reloaded = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(reloaded.conversationReadingAnchor(in: saved.threadID, history: recent.rows) == nil)
        // Moments upserts preserve absent rows and update only the selected ID.
        try db.upsertMoments(account, rows: [(.init(key: "100", value: Data("old".utf8)), 10),
                                             (.init(key: "200", value: Data("new".utf8)), 20)])
        try db.upsertMoments(account, rows: [(.init(key: "200", value: Data("changed".utf8)), 20)])
        let retained = try db.momentsRecords(account)
        precondition(retained.map(\.key) == ["200", "100"] && retained[0].value == Data("changed".utf8))
        let older = try db.momentsRecords(account, before: 10)
        precondition(older.map(\.key) == ["100"])
        do { _ = try db.momentsRecords("other_account"); preconditionFailure("foreign archive") }
        catch InboxError.invalidSnapshot {}
        try sql(db.url, "CREATE TRIGGER reject_moments BEFORE INSERT ON local_records WHEN NEW.collection='moments' AND NEW.id='300' BEGIN SELECT RAISE(ABORT, 'fixture'); END")
        do {
            try db.upsertMoments(account, rows: [(.init(key: "200", value: Data("must rollback".utf8)), 20), (.init(key: "300", value: Data([1])), 30)])
            preconditionFailure("partial archive commit")
        } catch InboxError.invalidSnapshot {}
        let unchangedArchive = try db.momentsRecords(account)
        precondition(unchangedArchive == retained)
        let stillGeneration = try db.load(account: account).generation
        precondition(stillGeneration == result.generation)
        print("SQLite reading positions and operational journal checks passed")
    }

    @MainActor
    private static func echoDedupe(at root: URL) async throws {
        let account = "echo_fixture"
        let legacy = DiskInbox(url: root.appendingPathComponent("echo-inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        var snapshot = InboxSnapshot(account: account)
        let operation = "e10193ee-f38d-4e40-b4aa-80f89562cf30"
        let clientID = TextDelivery.protocolID(for: operation)
        let timestamp: UInt32 = 1_700_000_000
        let delivery = TextDelivery(operation: operation, clientID: clientID, createdAt: timestamp,
                                    account: account, recipient: "fixture_peer", phase: .accepted, serverID: "101")
        let sent = ChatMessage(id: "local-" + operation, threadID: "fixture_peer", body: "echo", outgoing: true,
                               timestamp: Double(timestamp), delivery: delivery)
        snapshot.cursor = [20]
        snapshot.messages = [sent]
        try legacy.save(JSONEncoder().encode(snapshot))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let before = try store.timelinePage("fixture_peer")
        precondition(before.rows == [sent])
        var echo = sent
        echo = .init(id: "101", threadID: echo.threadID, body: echo.body, outgoing: true, timestamp: echo.timestamp)
        await store.refreshLive(authorized: { true }) { cursor in
            precondition(cursor == [20])
            return .init(cursor: [21], hasMore: false, messages: [echo], deferred: [])
        }
        let after = try store.timelinePage("fixture_peer")
        precondition(after.rows == [echo] && !store.snapshot.didReadDeferredMessages)
        let records = try db.load(account: account)
        precondition(records.snapshot?.messages == [sent, echo] && records.snapshot?.cursor == [21])
    }

    @MainActor
    private static func scrollReads(at root: URL) async throws {
        let account = "scroll_fixture", thread = "fixture_peer"
        let legacy = DiskInbox(url: root.appendingPathComponent("scroll-inbox.json"), liveCheckpoint: true)
        let connection = TestPageLimit()
        let db = SQLiteInbox(legacy: legacy, testPageLimit: { connection.didConnect(); return nil })
        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [42]
        snapshot.messages = (1...121).map { row($0) }
        snapshot.messages[120].quoteServerID = "1"
        snapshot.messages[119].quoteServerID = "5000"
        snapshot.unread = [thread: 1]
        snapshot.unreadMessageKeys = [row(121).key]
        try legacy.save(JSONEncoder().encode(snapshot))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(store.isKnownIdentity(thread))
        let opened = connection.opens
        let latest = try await store.loadTimeline(thread, request: .latest)
        precondition(connection.opens == opened + 1)
        precondition(latest.rows.count == 60 && latest.hasOlder && latest.rows.first?.id == "62")
        let epoch = store.timelineContentRevision
        let afterLoad = connection.opens
        for _ in 0..<10 {
            for item in latest.rows {
                _ = store.preview(for: item, cachedOnly: true)
                _ = store.quotedMedia(for: item.key, cachedOnly: true)
                _ = store.quoteOriginal(item.key, cachedOnly: true)
                _ = store.sentMediaReference(for: item, cachedOnly: true)
                _ = store.recallTarget(item.key, cachedOnly: true)
                _ = store.picture(for: item.key, cachedOnly: true)
            }
        }
        precondition(connection.opens == afterLoad)
        precondition(store.preview(for: latest.rows.last!, cachedOnly: true) == .available("1", "fixture"))
        precondition(store.preview(for: latest.rows[58], cachedOnly: true) == .missing)
        store.markRead(thread)
        precondition(store.timelineContentRevision == epoch)
        let beforeOlder = connection.opens
        let older = try await store.loadTimeline(thread, request: .older(latest.rows.first!))
        precondition(connection.opens == beforeOlder + 1 && older.rows.count == 60 && older.rows.last?.id == "61")
        let remaining = try await store.loadTimeline(thread, request: .older(older.rows.first!))
        precondition(remaining.rows == [row(1)] && !remaining.hasOlder)
        let beforeTrim = connection.opens
        precondition(store.localReadMessage(row(61).key, thread: thread, cachedOnly: true) != nil)
        store.retainTimelineCache(latest.rows, in: thread)
        precondition(store.localReadMessage(row(61).key, thread: thread, cachedOnly: true) == nil)
        precondition(store.preview(for: latest.rows.last!, cachedOnly: true) == .available("1", "fixture"))
        precondition(connection.opens == beforeTrim)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [43], hasMore: false, messages: [], deferred: [], recalls: [row(1).key])
        }
        precondition(store.timelineContentRevision != epoch)
        precondition(store.preview(for: latest.rows.last!, cachedOnly: true) == .recalled)
        print("Timeline scroll: 60 rows and dependencies in one connection; 600 row builds with zero SQLite opens; stable paging and recall privacy.")
    }

    @MainActor
    private static func firstReadDuringSync(at root: URL) async throws {
        let account = "first_page_fixture", thread = "fixture_peer"
        let legacy = DiskInbox(url: root.appendingPathComponent("first-page-inbox.json"), liveCheckpoint: true)
        let connection = TestPageLimit()
        let db = SQLiteInbox(legacy: legacy, testPageLimit: { connection.didConnect(); return nil })
        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [51]
        snapshot.messages = [row(1)]
        snapshot.unread = [thread: 1]
        snapshot.unreadMessageKeys = [row(1).key]
        try legacy.save(JSONEncoder().encode(snapshot))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(store.isKnownIdentity(thread))

        // Reproduce the background read racing a metadata-only "mark read".
        let readGate = connection.blockNextOpen()
        let first = Task { @MainActor in try await store.loadTimeline(thread, request: .latest) }
        try await waitForOpen(readGate)
        store.markRead(thread)
        readGate.release()
        let firstRows = try await first.value.rows
        precondition(firstRows == [row(1)] && store.unread(in: thread) == 0)

        // A real message commit changes both generation and content revision.
        let syncGate = connection.blockNextOpen()
        let second = Task { @MainActor in try await store.loadTimeline(thread, request: .latest) }
        try await waitForOpen(syncGate)
        await store.refreshLive(authorized: { true }) { cursor in
            precondition(cursor == [51])
            return .init(cursor: [52], hasMore: false, messages: [row(2)], deferred: [])
        }
        syncGate.release()
        let current = try await second.value.rows
        precondition(current == [row(1), row(2)] && store.snapshot.cursor == [52])
        print("Timeline first page: normal rows survive concurrent mark-read and message commits.")
    }

    @MainActor
    private static func scopedSyncAndSearch(at root: URL) async throws {
        let account = "scoped_fixture", first = "fixture_peer", other = "another_peer"
        let legacy = DiskInbox(url: root.appendingPathComponent("scoped-inbox.json"), liveCheckpoint: true)
        let connection = TestPageLimit()
        let db = SQLiteInbox(legacy: legacy, testPageLimit: { connection.didConnect(); return nil })
        let original = row(1, body: "周末测试")
        var quote = row(2, body: "收到")
        quote.quoteServerID = "1"
        quote.embeddedQuote = .init(kind: .text, text: "周末测试", truncated: false)
        let unrelated = ChatMessage(id: "1", threadID: other, body: "周末出门", outgoing: false,
                                    timestamp: original.timestamp)
        let newest = row(4, body: "索引更新")
        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [61]
        snapshot.messages = [original, quote, unrelated]
        snapshot.unread = [first: 1, other: 1]
        snapshot.unreadMessageKeys = [original.key, unrelated.key]
        try legacy.save(JSONEncoder().encode(snapshot))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        precondition(store.isKnownIdentity(first))
        let pinnedRevision = store.timelineRevision(for: other)
        let old = store.snapshot
        let request = InboxSearchRequest("周末", scope: .messages, categories: [], messageLimit: 1)!
        let found = await store.searchInboxInBackground(request, revision: store.inboxSearchRevision) { true }
        precondition(found?.messageCount == 2 && found?.messages.count == 1)
        precondition(!old.didReadDeferredMessages)

        // Leave the background write suspended before it opens its
        // transaction; the main actor must still be usable and no cursor has
        // been published. The first connection belongs to scoped selection.
        let gate = connection.blockNextOpen(skipping: 1)
        let receive = Task { @MainActor in
            await store.refreshLive(authorized: { true }) { cursor in
                precondition(cursor == [61])
                return .init(cursor: [62], hasMore: false, messages: [newest], deferred: [],
                             recalls: [original.key], readCutoffs: [first: UInt32(original.timestamp)])
            }
        }
        try await waitForOpen(gate)
        precondition(!gate.onMainThread && store.snapshot.cursor == [61])
        gate.release()
        await receive.value
        precondition(!old.didReadDeferredMessages && !store.snapshot.didReadDeferredMessages)
        precondition(store.snapshot.cursor == [62] && store.unread(in: first) == 1 && store.unread(in: other) == 1)
        precondition(store.timelineRevision(for: other) == pinnedRevision)
        let page = try await store.loadTimeline(first, request: .latest)
        precondition(page.rows.first?.body == original.body && page.rows[1].embeddedQuote == nil)
        let otherPage = try await store.loadTimeline(other, request: .latest)
        precondition(otherPage.rows == [unrelated])
        let searched = await store.searchInboxInBackground(request, revision: store.inboxSearchRevision) { true }
        precondition(searched?.messageCount == 1 && searched?.messages.first?.id == unrelated.key)
        let oneChar = InboxSearchRequest("周", scope: .messages, categories: [], messageLimit: 5)!
        let single = await store.searchInboxInBackground(oneChar, revision: store.inboxSearchRevision) { true }
        precondition(single?.messages.map(\.id) == [unrelated.key])
        let beforeRead = store.snapshot
        let boundary = store.conversationReadBoundary(first)!
        let driver = ScopedReadFixture(account: account)
        let result = await store.syncConversationRead(boundary, confirmedThread: first, using: driver)
        precondition(result == .accepted && store.unread(in: first) == 0 && store.unread(in: other) == 1)
        precondition(!beforeRead.didReadDeferredMessages)
        // Cancellation while an uncommitted background write is queued
        // must not advance the cursor or notify the connection.
        let cancelGate = connection.blockNextOpen(skipping: 1)
        var announced = false
        let cancel = Task { @MainActor in
            await store.refreshLive(authorized: { true }, didCommit: { announced = true }) { cursor in
                precondition(cursor == [62])
                return .init(cursor: [63], hasMore: false, messages: [row(5)], deferred: [])
            }
        }
        try await waitForOpen(cancelGate)
        cancel.cancel()
        cancelGate.release()
        await cancel.value
        let checkpoint = try db.load(account: account, light: true)
        precondition(!announced && checkpoint.snapshot?.cursor == [62] && store.snapshot.cursor == [62])
        print("Scoped SQLite: non-main receive write, recall and read isolation, unchanged thread revision, and exact short Chinese search passed.")
    }

    @MainActor
    private static func fullTextSearch(at root: URL) async throws {
        let account = "search_fixture", thread = "fixture_peer", other = "aaa_peer"
        let legacy = DiskInbox(url: root.appendingPathComponent("full-text-inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        let original = row(1, body: "蓝鲸游过")
        // A one-character hit, but not a contiguous two-character hit.
        let different = row(2, body: "蓝色的鲸")
        var quote = row(3, body: "引用回复")
        quote.quoteServerID = original.id
        quote.embeddedQuote = .init(kind: .text, text: original.body, truncated: false)
        let punctuation = row(4, body: #"他说 "AND" 到了"#)
        let folded = row(5, body: "ＡＢＣ café")
        var seed = InboxSnapshot(account: account)
        seed.cursor = [71]
        seed.messages = [original, different, quote, punctuation, folded] + (6...25).map { row($0) }
        try legacy.save(JSONEncoder().encode(seed))
        let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
        let unopenedHistory = store.snapshot
        // Stop after a partial batch. An arrival that sorts before the
        // checkpoint must still get indexed on the normal receive write.
        let firstBatch = try db.buildSearchBatch(account: account, limit: 2)
        precondition(!firstBatch)
        let later = ChatMessage(id: "1", threadID: other, body: "也有蓝鲸", outgoing: false,
                                timestamp: original.timestamp + 10)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [72], hasMore: false, messages: [later], deferred: [])
        }
        let generation = store.historyStorageRevision!
        func search(_ term: String, limit: Int = 10) async -> InboxSearchResults? {
            let input = InboxSearchRequest(term, scope: .messages, categories: [], messageLimit: limit)!
            return await store.searchInboxInBackground(input, revision: store.inboxSearchRevision) { true }
        }
        let two = await search("蓝鲸", limit: 1)
        precondition(two?.messageCount == 2 && two?.messages.map(\.id) == [later.key])
        let one = await search("鲸")
        precondition(one?.messageCount == 3 && one?.messages.map(\.id) == [later.key, different.key, original.key])
        let literal = await search(#""AND""#)
        precondition(literal?.messages.map(\.id) == [punctuation.key])
        let normalized = await search("cafe")
        precondition(normalized?.messages.map(\.id) == [folded.key])
        var candidates: [MessageKey] = []
        try db.scanSearchMatches("蓝鲸", account: account, generation: generation, includes: { _ in true },
                                 visit: { candidates.append($0.key) })
        precondition(Set(candidates) == [original.key, later.key] && candidates.count == 2)
        precondition(!unopenedHistory.didReadDeferredMessages && !store.snapshot.didReadDeferredMessages)

        let queryQuote = await search("引用回复")
        precondition(queryQuote?.messages.map(\.id) == [quote.key])
        let window = try await store.loadTimeline(thread, request: .around(queryQuote!.messages[0].id))
        precondition(window.rows.contains { $0.key == quote.key })
        precondition(window.rowsByKey[original.key]?.first?.body == original.body)

        // If removing the recalled message's FTS entry fails, neither
        // redaction nor cursor advancement may be partially published.
        try sql(db.url, """
            CREATE TRIGGER reject_search_redaction BEFORE DELETE ON message_search_ids
            WHEN OLD.thread='fixture_peer' AND OLD.message='1'
            BEGIN SELECT RAISE(ABORT,'fixture cannot delete index entry'); END;
            """)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [73], hasMore: false, messages: [], deferred: [], recalls: [original.key])
        }
        precondition(store.snapshot.cursor == [72] && !store.isRecalled(original.key))
        try sql(db.url, "DROP TRIGGER reject_search_redaction")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [73], hasMore: false, messages: [], deferred: [], recalls: [original.key])
        }
        candidates.removeAll()
        try db.scanSearchMatches("蓝鲸", account: account, generation: store.historyStorageRevision!,
                                 includes: { _ in true }, visit: { candidates.append($0.key) })
        precondition(candidates == [later.key] && store.snapshot.cursor == [73] && store.isRecalled(original.key))
        let retained = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }
        precondition(retained?.retainedRecalledMessage(original.key) == original)
        let quotedAgain = await search("引用回复")
        let context = try await store.loadTimeline(thread, request: .around(quotedAgain!.messages[0].id))
        precondition(context.rows.first(where: { $0.key == quote.key })?.embeddedQuote == nil)
        precondition(context.rowsByKey[original.key]?.first?.body == original.body)
        precondition(!store.snapshot.didReadDeferredMessages)
        print("FTS5: one/two Han characters, quoted punctuation, accent folding, bounded newest results, partial backfill, exact quote jump, recall removal and rollback passed.")
    }

    private static func waitForOpen(_ gate: TestReadGate) async throws {
        for _ in 0..<200 {
            if gate.entered { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw InboxError.invalidSnapshot
    }

    @MainActor
    private static func benchmark(_ mode: String, at root: URL) async throws {
        let account = "benchmark_fixture"
        let legacy = DiskInbox(url: root.appendingPathComponent("benchmark-inbox.json"), liveCheckpoint: true)
        let db = SQLiteInbox(legacy: legacy)
        let count = 120_000
        if mode == "--prepare" {
            var snapshot = InboxSnapshot(account: account)
            snapshot.cursor = [200]
            snapshot.messages = (1...count).map { i in
                .init(id: String(i), threadID: "fixture-" + String(i % 60),
                      body: String(repeating: "historical text ", count: 20),
                      outgoing: false, timestamp: Double(1_700_000_000 + i))
            }
            let generation = try db.initialize(snapshot)
            try db.ensureTimeline(account: account, generation: generation)
            try db.finishMigration()
            print("fixture rows=\(count) threads=60")
            return
        }
        let start = ContinuousClock.now
        if mode == "--full" {
            let loaded = try db.load(account: account)
            precondition(loaded.snapshot?.messages.count == count)
        } else if mode == "--indexed" {
            let store = await DemoStore.openLiveInbox(account: account, disk: legacy, sqlite: db) { true }!
            let list = store.conversationListing("", categories: [])
            precondition(store.hasOpenLiveInbox && list.latest.count == 60 && !store.snapshot.didReadDeferredMessages)
        } else { throw InboxError.invalidPayload }
        print("\(mode) elapsed=\(start.duration(to: .now))")
    }

    private static func row(_ id: Int, body: String = "fixture") -> ChatMessage {
        .init(id: String(id), threadID: "fixture_peer", body: body, outgoing: false,
              timestamp: 1_700_000_000 + Double(id))
    }

    private static func sql(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw InboxError.invalidSnapshot
        }
    }

}

private final class TestPageLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var limit: Int?
    private var connections = 0
    private var nextGate: TestReadGate?
    private var opensBeforeGate = 0
    var opens: Int { lock.withLock { connections } }
    func didConnect() {
        let gate: TestReadGate? = lock.withLock {
            connections += 1
            if opensBeforeGate > 0 { opensBeforeGate -= 1; return nil }
            let gate = nextGate
            nextGate = nil
            return gate
        }
        gate?.wait()
    }
    func blockNextOpen(skipping count: Int = 0) -> TestReadGate {
        lock.withLock {
            let gate = TestReadGate()
            nextGate = gate
            opensBeforeGate = count
            return gate
        }
    }
    var value: Int? { lock.withLock { limit } }
    func set(_ limit: Int?) { lock.withLock { self.limit = limit } }
}


private final class TestReadGate: @unchecked Sendable {
    private let ready = NSLock()
    private var isEntered = false
    private var main = false
    var onMainThread: Bool { ready.withLock { main } }
    private let resume = DispatchSemaphore(value: 0)
    var entered: Bool { ready.withLock { isEntered } }
    func wait() {
        ready.withLock { main = Thread.isMainThread; isEntered = true }
        _ = resume.wait(timeout: .now() + .seconds(5))
    }
    func release() { resume.signal() }
}


private struct ScopedReadFixture: ConversationReadDriver {
    let account: String
    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult {
        .init(.accepted, operation: attempt.operation, boundary: attempt.boundary)
    }
}
