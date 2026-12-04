import Foundation
import CryptoKit

@MainActor
@main
private enum CloudFavoritesChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try verifyBatchDeleteSyncConfirmation(folder)
        try verifySingleFavoriteDeleteConfirmation(folder)
        try verifySingleFavoriteEditReadbackJournal(folder)
        try verifyMetadataIndexWorklistResume(folder)
        try verifyInlineFavoriteSaveDiagnostics(folder)
        try verifyFavoriteDateSearch(folder)
        try verifyDurableContinuation(folder)
        try verifyFreshSyncChain(folder)
        var entries = CloudFavoriteEntryReads<String>()
        try check(!entries.claim(nil))
        try check(entries.claim("account-a/lease-a/1"))
        try check(!entries.claim(nil)) // Temporarily hidden or busy.
        try check(!entries.claim("account-a/lease-a/1")) // Stop/failure cannot restart a chain.
        try check(entries.claim("account-a/lease-a/2"))
        try check(entries.claim("account-b/lease-b/2"))
        try verifyCloudFavoriteTagIndex(folder)
        try verifyBatchDelete(folder)
        try verifyBatchTags(folder)
        let mine = CloudFavoritesCache(account: "fixture-cloud-one", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-cloud-two", directory: folder)
        let empty = try mine.load()
        var scope = empty
        for (id, type) in [(1, 1), (5, 5), (18, 18), (4, 4), (2, 2)] {
            scope.records[UInt32(id)] = .init(id: UInt32(id), sequence: 7, type: Int32(type),
                                             updated: 1, deleted: false, title: "", preview: "")
        }
        try check(FavoriteKind.offered == [.text, .link])
        try check(scope.offeredFavorites.map(\.id) == [5, 1])
        try check(Set(scope.offeredMetadataTargets.map(\.id)) == [1, 5])
        try check(scope.permitsOfferedWrite(.saveText("hello")) && scope.permitsOfferedWrite(.saveLink(title: "link", address: "https://example.org")))
        try check(scope.permitsOfferedWrite(.editText(id: 1, sequence: 7, text: "new")))
        try check(scope.permitsOfferedWrite(.editLink(id: 5, sequence: 7, title: "new", address: "https://example.org")))
        try check(!scope.permitsOfferedWrite(.editText(id: 5, sequence: 7, text: "wrong type")))
        try check(!scope.permitsOfferedWrite(.delete(id: 18, sequence: 7)))
        try check(!scope.permitsOfferedWrite(.tags(id: 4, sequence: 7, values: ["x"])))
        try check(!scope.permitsOfferedWrite(.delete(id: 1, sequence: 6)))
        try check(scope.records.count == 5 && scope.key == empty.key)

        let first = try mine.apply(.init(key: "AQ==", more: true, changes: [item(id: 1, seq: 4)]), against: empty)
        try check(first.favorites.map(\.id) == [1])
        try check(first.more && first.key == "AQ==")
        try check(other.load().favorites.isEmpty)
        let reopened = try mine.load()
        try check(first == reopened)
        do {
            _ = try mine.apply(.init(key: "Ag==", more: true, changes: [item(id: 2, seq: 1)]), against: empty)
            preconditionFailure("Old checkpoint must not replace the current inventory")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try mine.apply(.init(key: "AQ==", more: true, changes: []), against: first)
            preconditionFailure("Continuation must advance")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try mine.apply(.init(key: "Ag==", more: false, changes: [item(id: 1, seq: 4, note: "different")]), against: first)
            preconditionFailure("Conflicting same-sequence content must not commit")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(mine.load() == first)

        let second = try mine.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 1, seq: 5, deleted: true), item(id: 2, seq: 1)
        ]), against: first)
        try check(second.favorites.map(\.id) == [2])
        try check(!second.more)
        let third = try mine.apply(.init(key: "Aw==", more: false, changes: [item(id: 1, seq: 4)]), against: second)
        try check(third.favorites.map(\.id) == [2])
        try check(third.records[1]?.deleted == true)
        let end = try mine.apply(.init(key: "Aw==", more: false, changes: []), against: third)
        try check(end.favorites == third.favorites)
        try check(mine.load().key == "Aw==")
        try check(!CloudFavoritesCache.validKey("unchecked"))
        let review = try mine.begin(.saveText("private draft"))
        try check(review.target == nil)
        try check(mine.load().pending == review)
        try check(other.load().pending == nil)
        let fileContents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!fileContents.contains { $0.contains("private draft") })
        do {
            _ = try mine.begin(.delete(id: 2, sequence: 1))
            preconditionFailure("An uncertain operation must not allow a second write")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        let last = try mine.load()
        let synced = try mine.apply(.init(key: "BA==", more: false, changes: []), against: last)
        try check(synced.pending == review)
        do {
            try mine.finish(.init(operation: UUID(), kind: "save_text", target: nil))
            preconditionFailure("Only the exact attempt can release a write lock")
        } catch CloudFavoritesCache.Issue.changed {}
        try mine.finish(review)
        try check(mine.load().pending == nil)
        let url = "https://example.test/notes?a=1&b=2"
        let operation = UUID()
        let add = CloudFavoriteCommand.saveLink(title: "Example", address: url)
        let linkPayload = add.payload(operation: operation)
        try check(linkPayload["kind"] as? String == "save_link")
        try check(linkPayload["address"] as? String == url && linkPayload["id"] == nil)
        let linkReview = try mine.begin(add)
        try check(linkReview.kind == "save_link" && linkReview.target == nil)
        try mine.retainAcknowledgedSaveID(linkReview, id: 503)
        let pendingLink = try mine.load().pending!
        try check(pendingLink.operation == linkReview.operation && pendingLink.acknowledgedID == 503)
        do {
            try mine.finish(pendingLink, receipt: .init(outcome: .accepted, id: 504))
            preconditionFailure("A different readback ID must not clear the acknowledged save")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try mine.begin(add)
            preconditionFailure("Unverified acknowledged save must not automatically replay")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        try mine.acknowledgeUncertainty(pendingLink)
        try check(mine.load().pending == nil)
        let edit = CloudFavoriteCommand.editLink(id: 2, sequence: 99, title: "Edited", address: url)
        let editPayload = edit.payload(operation: operation)
        try check(editPayload["id"] as? UInt32 == 2 && editPayload["sequence"] as? UInt32 == 99)
        let editReview = try mine.begin(edit)
        try check(editReview.kind == "edit_link" && editReview.target == 2)
        try mine.finish(editReview)

        print("Cloud text and webpage favorites checks passed")
    }

    private static func verifyFavoriteDateSearch(_ folder: URL) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let march = calendar.date(from: .init(year: 2024, month: 3, day: 10, hour: 12))!
        let sameDay = CloudFavoriteDateRange(startDay: march, endDay: march, calendar: calendar)!
        let start = UInt32(sameDay.start!.timeIntervalSince1970)
        let end = UInt32(sameDay.endExclusive!.timeIntervalSince1970)
        try check(end - start == 23 * 3_600)
        try check(!sameDay.contains(start - 1) && sameDay.contains(start) && sameDay.contains(end - 1) && !sameDay.contains(end))
        let november = calendar.date(from: .init(year: 2024, month: 11, day: 3, hour: 12))!
        let fallDay = CloudFavoriteDateRange(startDay: november, endDay: november, calendar: calendar)!
        try check(fallDay.endExclusive!.timeIntervalSince(fallDay.start!) == 25 * 3_600)
        try check(CloudFavoriteDateRange(startDay: november, endDay: march, calendar: calendar) == nil)
        try check(CloudFavoriteDateRange(startDay: nil, endDay: nil, calendar: calendar) == nil)
        let throughDay = CloudFavoriteDateRange(startDay: nil, endDay: march, calendar: calendar)!
        let fromDay = CloudFavoriteDateRange(startDay: march, endDay: nil, calendar: calendar)!
        try check(throughDay.contains(start - 10) && !throughDay.contains(end))
        try check(fromDay.contains(end) && !fromDay.contains(start - 1) && !fromDay.contains(0) && !fromDay.contains(nil))
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcDay = CloudFavoriteDateRange(startDay: march, endDay: march, calendar: utc)!
        try check(sameDay.contains(end - 1) && !utcDay.contains(end - 1))

        let clip = CloudFavorite(id: 1, sequence: 3, type: 1, updated: end, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true, createdAt: start, creationIndexed: true)
        let shortClip = CloudFavorite(id: 2, sequence: 5, type: 5, updated: end - 1, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true,
            creationIndexed: true, dateFallsBackToUpdate: true)
        let legacy = CloudFavorite(id: 3, sequence: 5, type: 1, updated: start, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true)
        let unknown = CloudFavorite(id: 4, sequence: 5, type: 1, updated: start, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true, creationIndexed: true)
        let picture = CloudFavorite(id: 5, sequence: 5, type: 2, updated: start, deleted: false,
            title: "Road trip", preview: "", tags: ["work"], tagIndexed: true, createdAt: start, creationIndexed: true)
        let filter = CloudFavoriteSearchFilter(query: " road ", types: [1, 5], exactTag: "work", dateRange: sameDay)
        try check(filter.isFiltering && filter.searchesTags)
        try check([clip, shortClip, legacy, unknown, picture].filter(filter.matches).map(\.id) == [1, 2])
        try check([clip, shortClip, legacy, unknown, picture].filter(filter.hasUnknownDate).map(\.id) == [3, 4])
        try check(clip.favoriteDate == start && shortClip.favoriteDate == end - 1 && legacy.favoriteDate == nil)
        let all = CloudFavoriteSearchFilter(query: "", types: [], exactTag: nil, dateRange: nil)
        try check(!all.isFiltering && all.matches(legacy) && all.matches(unknown))
        try check(!all.matches(item(id: 6, seq: 1, deleted: true)))
        let noTag = CloudFavoriteSearchFilter(query: "road", types: [1], exactTag: "missing", dateRange: sameDay)
        try check(noTag.matchesScope(clip) && !noTag.matches(clip))

        let cache = CloudFavoritesCache(account: "fixture-favorite-date-index", directory: folder)
        let first = try cache.apply(.init(key: "AQ==", more: false, changes: [legacy, unknown, picture]), against: cache.load())
        try check(first.missingTagIndexCount == 0 && first.missingMetadataIndexCount == 1)
        let targets = first.tagIndexTargets(excluding: [], includeCreation: true)
        try check(targets == [.init(id: 3, sequence: 5)])
        func index(_ json: String) throws -> CloudFavoriteTagIndex {
            try JSONDecoder().decode(CloudFavoriteTagIndex.self, from: Data(json.utf8))
        }
        let received = try index("""
        {"entries":[{"id":3,"sequence":5,"inspected":true,"tags":null,"creationIndexed":true,"createdAt":\(start)}]}
        """)
        let indexed = try cache.applyTagIndex(received, targets: targets, against: first)
        try check(indexed.records[3]?.favoriteDate == start && indexed.records[3]?.tags == ["work"])
        try check(indexed.key == first.key && indexed.updated == first.updated && indexed.missingMetadataIndexCount == 0)
        let resumed = try cache.apply(.init(key: "Ag==", more: false, changes: [legacy]), against: indexed)
        try check(resumed.records[3]?.favoriteDate == start)
        var bad = legacy
        bad.createdAt = start + 1
        bad.creationIndexed = true
        do {
            _ = try cache.apply(.init(key: "Aw==", more: false, changes: [bad]), against: resumed)
            preconditionFailure("same Favorite version cannot have a different verified creation timestamp")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        for fields in ["\"createdAt\":0,\"creationIndexed\":true",
                       "\"createdAt\":12,\"creationIndexed\":null",
                       "\"dateFallsBackToUpdate\":true,\"createdAt\":12,\"creationIndexed\":true"] {
            let invalid = try index("""
            {"entries":[{"id":3,"sequence":5,"inspected":true,\(fields)}]}
            """)
            try check(!invalid.matches(targets))
        }
        let notInspected = try index("""
        {"entries":[{"id":3,"sequence":5,"inspected":false,"creationIndexed":true,"dateFallsBackToUpdate":true}]}
        """)
        try check(!notInspected.matches(targets))
        try check(cache.load() == resumed)
    }

    private static func verifyFreshSyncChain(_ folder: URL) throws {
        let account = "fixture-fresh-sync"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: account + "-other", directory: folder)
        let first = try cache.apply(.init(key: "AQ==", more: true, changes: [
            item(id: 1, seq: 10, note: "latest"), item(id: 2, seq: 6),
        ]), against: cache.load())
        let page = try cache.apply(.init(key: "Ag==", more: true, changes: [
            item(id: 3, seq: 5),
        ]), against: first)
        let pending = try cache.begin(.delete(id: 3, sequence: 5))
        let saved = try cache.load()
        let initialReplay = CloudFavoritesPage(key: "AQ==", more: true, changes: [
            item(id: 1, seq: 8, note: "old replay"),
        ])
        do {
            _ = try cache.apply(initialReplay, against: saved)
            preconditionFailure("A normal continuation must not accept the old cursor")
        } catch CloudFavoritesCache.Issue.cursorLoop {}
        do {
            _ = try cache.restartSync(with: initialReplay, against: page)
            preconditionFailure("A restart may not overwrite a newer journal")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try other.restartSync(with: initialReplay, against: saved)
            preconditionFailure("A restart must remain on the account that requested it")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try cache.restartSync(with: .init(key: "", more: false, changes: []), against: saved)
            preconditionFailure("A blank response must not discard a previously valid checkpoint")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(try cache.load() == saved)

        let resumed = try cache.restartSync(with: initialReplay, against: saved)
        try check(resumed.key == "AQ==" && resumed.more && resumed.continuationDigests?.count == 2)
        try check(resumed.records == saved.records && resumed.pending == pending)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let previous = try reopened.load()
        try check(previous == resumed)
        var confirmedDeletion = item(id: 3, seq: 6, deleted: true)
        confirmedDeletion.syncDeletion = true
        let complete = try reopened.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 1, seq: 11, note: "fresh"), confirmedDeletion,
        ]), against: previous)
        try check(complete.key == "Ag==" && !complete.more && complete.continuationDigests == nil)
        try check(complete.pending == nil && complete.records[3]?.syncDeletion == true)
        try check(complete.records[1]?.preview == "fresh" && complete.records[2] == saved.records[2])
    }

    private static func verifyDurableContinuation(_ folder: URL) throws {
        let directory = folder.appendingPathComponent("cursor-trail", isDirectory: true)
        let mine = CloudFavoritesCache(account: "fixture-page-chain", directory: directory)
        let other = CloudFavoritesCache(account: "fixture-page-other", directory: directory)
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        var snapshot = try mine.load()
        var knownTags = item(id: 4, seq: 1)
        knownTags.tags = []
        knownTags.tagIndexed = true
        var unknownTags = item(id: 8, seq: 1)
        unknownTags.tagIndexed = true
        for index in UInt8(1)...UInt8(13) {
            let row: CloudFavorite
            switch index {
            case 4: row = knownTags
            case 8: row = unknownTags
            case 11: row = .init(id: 11, sequence: 0, type: 2, updated: 1,
                                 deleted: false, title: "", preview: "image")
            case 12: row = item(id: 12, seq: 1, deleted: true)
            default: row = item(id: UInt32(index), seq: 1)
            }
            snapshot = try mine.apply(.init(key: key(index), more: true, changes: [row]), against: snapshot)
        }
        try check(snapshot.more && snapshot.favorites.count == 12)
        try check(snapshot.continuationDigests?.count == 14)
        try check(snapshot.unknownTagCount(for: nil) == 11 && snapshot.unknownTagCount(for: 2) == 1)
        try check(snapshot.unknownTagCount(for: 1) == 10 && snapshot.unknownTagCount(for: 18) == 0)
        let reopened = CloudFavoritesCache(account: mine.account, directory: directory)
        try check(reopened.load() == snapshot)
        try check(other.load().continuationDigests == nil)
        for more in [true, false] {
            do {
                _ = try reopened.apply(.init(key: key(2), more: more, changes: [item(id: 52, seq: 1)]), against: snapshot)
                preconditionFailure("a cursor must not return to an older page after reopening")
            } catch CloudFavoritesCache.Issue.cursorLoop {}
        }
        try check(reopened.load() == snapshot)
        let terminal = try reopened.apply(.init(key: key(13), more: false, changes: []), against: snapshot)
        try check(terminal.continuationDigests == nil && !terminal.more && terminal.records == snapshot.records)
        let laterPass = try reopened.apply(.init(key: key(2), more: true, changes: []), against: terminal)
        try check(laterPass.continuationDigests?.count == 2)

        // Older caches only stored the last checkpoint. Resume that
        // cursor without reissuing a request for the start of the list.
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        let file = files[0]
        var legacy = laterPass
        legacy.continuationDigests = nil
        try JSONEncoder().encode(legacy).write(to: file)
        let base = try reopened.load()
        try check(base.key == key(2) && base.more && base.continuationDigests == nil)
        let migrated = try reopened.apply(.init(key: key(3), more: true, changes: []), against: base)
        try check(migrated.continuationDigests?.count == 2)
        do {
            _ = try reopened.apply(.init(key: key(2), more: true, changes: []), against: migrated)
            preconditionFailure("a newly migrated trail must still detect cycles")
        } catch CloudFavoritesCache.Issue.cursorLoop {}

        // Construct the upper-bound snapshot directly for a cheap fixture.
        var capped = migrated
        capped.continuationDigests = (0..<12_000).map { String(format: "%064x", $0) } + [migrated.continuationDigests!.last!]
        try JSONEncoder().encode(capped).write(to: file)
        try check(reopened.load() == capped)
        do {
            _ = try reopened.apply(.init(key: key(4), more: true, changes: []), against: capped)
            preconditionFailure("do not drop visited cursors to continue")
        } catch CloudFavoritesCache.Issue.continuationLimit {}
        try check(reopened.load() == capped)
        try check(reopened.apply(.init(key: key(4), more: false, changes: []), against: capped).continuationDigests == nil)
        capped.continuationDigests = Array(repeating: migrated.continuationDigests!.last!, count: 2)
        try JSONEncoder().encode(capped).write(to: file)
        do { _ = try reopened.load(); preconditionFailure("duplicate cursor digest persisted") }
        catch CloudFavoritesCache.Issue.damaged {}
    }

    private static func verifySingleFavoriteDeleteConfirmation(_ folder: URL) throws {
        let id: UInt32 = 341
        let reviewed: UInt32 = 7
        let account = "fixture-single-delete-confirmation"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: account + "-other", directory: folder)
        let command = CloudFavoriteCommand.delete(id: id, sequence: reviewed)
        func row(_ sequence: UInt32, id otherID: UInt32? = nil, deleted: Bool = true, marked: Bool? = true,
                 type: Int32 = 1, updated: UInt32 = 1) -> CloudFavorite {
            .init(id: otherID ?? id, sequence: sequence, type: type, updated: updated,
                  deleted: deleted, title: "", preview: deleted ? "" : "hello", syncDeletion: marked)
        }
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        let original = row(reviewed, deleted: false, marked: nil)
        _ = try cache.apply(.init(key: key(1), more: false, changes: [original]), against: cache.load())
        do {
            _ = try cache.begin(.delete(id: id, sequence: UInt32.max))
            preconditionFailure("A fresh deletion cannot promise a nonexistent higher version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(cache.load().pending == nil)
        let historicalMaximum = try JSONDecoder().decode(CloudFavoritesCache.Review.self, from: JSONEncoder().encode(
            CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: UInt32.max)))
        try check(historicalMaximum.valid && historicalMaximum.expectedDeleteSequence == UInt32.max)
        let attempt = try cache.begin(command)
        try check(attempt.target == id && attempt.expectedDeleteSequence == reviewed &&
                  attempt.singleDeleteTarget == .init(id: id, sequence: reviewed) && attempt.deleteAcknowledged == nil)
        try check(command.payload(operation: attempt.operation)["sequence"] as? UInt32 == reviewed)
        try check(!row(0).valid && !row(reviewed, deleted: false).valid && !row(reviewed, marked: false).valid)
        for invalid in [
            CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: 0),
            .init(operation: UUID(), kind: "delete", target: id, deleteAcknowledged: true),
            .init(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: reviewed, deleteAcknowledged: false),
            .init(operation: UUID(), kind: "tags", target: id, expectedDeleteSequence: reviewed),
            .init(operation: UUID(), kind: "delete", target: id, acknowledgedID: id, expectedDeleteSequence: reviewed)
        ] {
            try check(!invalid.valid && invalid.singleDeleteTarget == nil)
        }
        let ack = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data("{\"outcome\":\"accepted\",\"id\":\(id)}".utf8))
        do {
            try cache.finish(attempt, receipt: ack)
            preconditionFailure("A single RPC acknowledgement must not resolve deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            try cache.finish(attempt)
            preconditionFailure("A receipt-free clear must not resolve a modern single deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        let rawExtra = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data(
            "{\"outcome\":\"accepted\",\"id\":\(id),\"noteSaveIssue\":null}".utf8))
        let unknownExtra = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data(
            "{\"outcome\":\"accepted\",\"id\":\(id),\"unverifiedExtra\":true}".utf8))
        for invalid in [
            CloudFavoriteReceipt(outcome: .needsReview, id: id), .init(outcome: .accepted, id: id + 1),
            .init(outcome: .accepted, id: nil), .init(outcome: .accepted, id: 0),
            .init(outcome: .accepted, id: id, deleteResults: []), .init(outcome: .accepted, id: id, tagResults: []),
            .init(outcome: .accepted, id: id, inlineSaveIssue: .readbackUnconfirmed), rawExtra, unknownExtra
        ] {
            do {
                try cache.recordSingleDeleteAcknowledgement(attempt, receipt: invalid)
                preconditionFailure("Extra or incorrect data must not stamp an acknowledgement")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            try check(cache.load().pending == attempt)
        }
        let otherAttempt = try other.begin(command)
        do {
            try other.recordSingleDeleteAcknowledgement(attempt, receipt: ack)
            preconditionFailure("Wrong account's pending deletion must not change")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(other.load().pending == otherAttempt)
        var wrongVersion = attempt
        wrongVersion.expectedDeleteSequence = reviewed + 1
        do {
            try cache.recordSingleDeleteAcknowledgement(wrongVersion, receipt: ack)
            preconditionFailure("ID alone is not the proof for a reviewed operation")
        } catch CloudFavoritesCache.Issue.changed {}

        try cache.recordSingleDeleteAcknowledgement(attempt, receipt: ack)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        var before = try reopened.load()
        let stamped = before.pending!
        try check(stamped.operation == attempt.operation && stamped.deleteAcknowledged == true &&
                  stamped.acknowledgedSaveID == nil && before.records[id] == original)
        try reopened.recordSingleDeleteAcknowledgement(stamped, receipt: ack) // already durable
        do {
            _ = try reopened.begin(.saveText("不可越过待确认删除"))
            preconditionFailure("The ack does not enable a second write")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        do {
            try reopened.finish(stamped, receipt: .init(outcome: .notSubmitted, id: nil))
            preconditionFailure("A conflicting later result cannot undo an acknowledgement")
        } catch CloudFavoritesCache.Issue.invalidPage {}

        let notEnough: [[CloudFavorite]] = [
            [row(99, id: 342)], [row(6)], [row(7)], [row(9, deleted: false, marked: nil)],
            [row(8)], [row(11, marked: nil, type: 8, updated: 40)]
        ]
        for (index, changes) in notEnough.enumerated() {
            before = try reopened.apply(.init(key: key(UInt8(index + 2)), more: false, changes: changes), against: before)
            try check(before.pending == stamped)
        }
        let restarted = CloudFavoritesCache(account: account, directory: folder)
        try check(restarted.load() == before && before.records[id]?.sequence == 11 && before.records[id]?.syncDeletion == nil)
        let empty = try restarted.apply(.init(key: before.key, more: false, changes: []), against: before)
        try check(empty.pending == stamped)
        let explicit = row(11, type: 0, updated: 30)
        do {
            _ = try restarted.apply(.init(key: key(8), more: false, changes: [explicit, explicit]), against: empty)
            preconditionFailure("A rejected page cannot confirm deletion")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(restarted.load() == empty)
        let verified = try restarted.apply(.init(key: key(8), more: false, changes: [explicit]), against: empty)
        try check(verified.pending == nil && verified.records[id] == explicit && restarted.load() == verified)

        // A previously cached marker may survive a same-version detail
        // projection, but only incoming Cmd200 proof can confirm.
        let later = try restarted.begin(.delete(id: id, sequence: 10))
        let cached = try restarted.load()
        let cachedOnly = try restarted.apply(.init(key: cached.key, more: false, changes: []), against: cached)
        try check(cachedOnly.pending == later)
        do {
            _ = try restarted.apply(.init(key: key(9), more: false, changes: [row(11, type: 8, updated: 40)]), against: cachedOnly)
            preconditionFailure("A conflicting sync event must not overwrite prior sync proof at the same version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(restarted.load() == cachedOnly)
        let unmarked = try restarted.apply(.init(key: key(9), more: false,
            changes: [row(11, marked: nil, type: 0, updated: 30)]), against: cachedOnly)
        try check(unmarked.pending == later && unmarked.records[id]?.syncDeletion == true)
        try restarted.acknowledgeUncertainty(later)
        try check(restarted.load().pending == nil)

        let pendingUnknown = try other.load()
        let goalReached = try other.apply(.init(key: key(1), more: false, changes: [row(8)]), against: pendingUnknown)
        try check(otherAttempt.deleteAcknowledged == nil && goalReached.pending == nil)
        let tags = try other.begin(.tags(id: id, sequence: 8, values: ["保留挂起"]))
        let withTags = try other.apply(.init(key: key(2), more: false, changes: [row(9)]), against: other.load())
        try check(withTags.pending == tags)

        // A pre-upgrade format-1 journal has no reviewed delete sequence.
        let legacyDirectory = folder.appendingPathComponent("legacy-single-delete", isDirectory: true)
        let legacyCache = CloudFavoritesCache(account: account + "-legacy", directory: legacyDirectory)
        var old = try legacyCache.apply(.init(key: key(1), more: false, changes: [original]), against: legacyCache.load())
        let oldReview = CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id)
        old.pending = oldReview
        let files = try FileManager.default.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        try JSONEncoder().encode(old).write(to: files[0], options: .atomic)
        let legacy = try legacyCache.load()
        try check(legacy.pending?.valid == true && legacy.pending?.singleDeleteTarget == nil)
        do {
            try legacyCache.recordSingleDeleteAcknowledgement(oldReview, receipt: ack)
            preconditionFailure("A legacy pending deletion cannot be stamped without a version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let legacyTombstone = try legacyCache.apply(.init(key: key(2), more: false, changes: [row(8)]), against: legacy)
        try check(legacyTombstone.pending == oldReview)
        try legacyCache.acknowledgeUncertainty(oldReview)
        try check(legacyCache.load().pending == nil)
    }

    private static func verifySingleFavoriteEditReadbackJournal(_ folder: URL) throws {
        let target: UInt32 = 311
        let sequence: UInt32 = 19
        let edits: [CloudFavoriteCommand] = [
            .tags(id: target, sequence: sequence, values: ["已复核标签"]),
            .editText(id: target, sequence: sequence, text: "已复核文字"),
            .editLink(id: target, sequence: sequence, title: "已复核网页", address: "https://example.invalid/reviewed")
        ]
        let original = item(id: target, seq: sequence, note: "上一次已同步的摘要")
        let decoder = JSONDecoder()
        let unverified = try decoder.decode(CloudFavoriteReceipt.self, from: Data("""
        {"outcome":"needs_review","id":\(target)}
        """.utf8))
        let confirmed = try decoder.decode(CloudFavoriteReceipt.self, from: Data("""
        {"outcome":"accepted","id":\(target)}
        """.utf8))
        for command in edits {
            let account = "fixture-single-write-\(command.kind)"
            let cache = CloudFavoritesCache(account: account, directory: folder)
            let other = CloudFavoritesCache(account: account + "-other", directory: folder)
            _ = try cache.apply(.init(key: "AQ==", more: false, changes: [original]), against: cache.load())
            let attempt = try cache.begin(command)
            let payload = command.payload(operation: attempt.operation)
            try check(payload["kind"] as? String == command.kind && attempt.kind == command.kind &&
                      payload["sequence"] as? UInt32 == sequence && payload["id"] as? UInt32 == target &&
                      attempt.target == target && !attempt.isInlineSave && attempt.acknowledgedSaveID == nil)

            // A post-ack readback miss may include the exact existing ID;
            // neither that ID nor a transport-unknown receipt is success.
            for receipt in [unverified, .init(outcome: .needsReview, id: nil)] {
                do {
                    try cache.finish(attempt, receipt: receipt)
                    preconditionFailure("Unverified single edit may not resolve the journal")
                } catch CloudFavoritesCache.Issue.changed {}
                try check(cache.load().pending == attempt)
                try check(cache.recordInlineSaveAcknowledgement(attempt, receipt: receipt) == nil)
            }
            do {
                try cache.retainAcknowledgedSaveID(attempt, id: target)
                preconditionFailure("An existing target is never a newly returned save ID")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            let reopened = CloudFavoritesCache(account: account, directory: folder)
            let beforeSync = try reopened.load()
            try check(beforeSync.pending == attempt && beforeSync.pending?.acknowledgedSaveID == nil)
            try check(beforeSync.records[target] == original)
            let whilePending = try reopened.apply(.init(key: "AQ==", more: false, changes: []), against: beforeSync)
            try check(whilePending.pending == attempt && whilePending.records[target] == original)
            do {
                _ = try reopened.begin(.saveText("试图写入另一项"))
                preconditionFailure("No second write is permitted while readback is pending")
            } catch CloudFavoritesCache.Issue.pendingWrite {}

            for wrongID: UInt32? in [nil, 0, target + 1] {
                do {
                    try reopened.finish(attempt, receipt: .init(outcome: .accepted, id: wrongID))
                    preconditionFailure("Wrong verification target may not resolve a single edit")
                } catch CloudFavoritesCache.Issue.invalidPage {}
            }
            let otherAttempt = try other.begin(command)
            do {
                try other.finish(attempt, receipt: confirmed)
                preconditionFailure("The same item number is not proof for another account")
            } catch CloudFavoritesCache.Issue.changed {}
            try check(other.load().pending == otherAttempt)
            let wrongKind = CloudFavoritesCache.Review(operation: attempt.operation,
                kind: command.kind == "tags" ? "edit_text" : "tags", target: target)
            let staleOperation = CloudFavoritesCache.Review(operation: UUID(), kind: command.kind, target: target)
            for wrongReview in [wrongKind, staleOperation] {
                do {
                    try reopened.finish(wrongReview, receipt: confirmed)
                    preconditionFailure("Another command or operation cannot use this verified ID")
                } catch CloudFavoritesCache.Issue.changed {}
                do {
                    try reopened.acknowledgeUncertainty(wrongReview)
                    preconditionFailure("Manual resolution is also exact to the saved operation")
                } catch CloudFavoritesCache.Issue.changed {}
            }
            try check(reopened.load() == whilePending)

            // Cover both deliberate recovery paths; neither optimistically
            // changes the inventory or synthesizes a new Favorite ID.
            if command.kind == "edit_text" {
                try reopened.acknowledgeUncertainty(attempt)
            } else {
                try reopened.finish(attempt, receipt: confirmed)
            }
            let after = try reopened.load()
            try check(after.pending == nil && after.key == whilePending.key && after.records == whilePending.records &&
                      after.noteEditWatermarks == whilePending.noteEditWatermarks)
        }
    }

    private static func verifyInlineFavoriteSaveDiagnostics(_ folder: URL) throws {
        typealias Stage = CloudFavoriteInlineSaveIssue
        let text = "save_text"
        let link = "save_link"
        let decoder = JSONDecoder()
        func receipt(_ stage: Any?, outcome: String, id: UInt32? = nil,
                     extra: [String: Any] = [:]) throws -> CloudFavoriteReceipt {
            var fields = extra
            fields["outcome"] = outcome
            fields["id"] = id
            fields["inlineSaveIssue"] = stage
            return try decoder.decode(CloudFavoriteReceipt.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let valid: [(Stage, String, UInt32?)] = [
            (.registrationRefused, "rejected", nil),
            (.registrationResourcesRefused, "rejected", nil),
            (.registrationUnconfirmed, "needs_review", nil),
            (.readbackUnconfirmed, "needs_review", 403)
        ]
        for (stage, outcome, id) in valid {
            let proof = try receipt(stage.rawValue, outcome: outcome, id: id)
            try check(proof.inlineSaveIssue == stage)
            try check(proof.admittedInlineSaveIssue(for: text) == stage && proof.admittedInlineSaveIssue(for: link) == stage)
            try check(proof.retainableInlineSaveAcknowledgement(for: text) == id)
            for wrongRoute in ["save_note", "save_mixed_note", "save_chat_visual", "edit_link", "delete_batch", "save_Link"] {
                try check(proof.admittedInlineSaveIssue(for: wrongRoute) == nil)
                try check(proof.retainableInlineSaveAcknowledgement(for: wrongRoute) == nil)
            }
            for wrongOutcome in ["accepted", "rejected", "not_submitted", "needs_review"].filter({ $0 != outcome }) {
                try check(receipt(stage.rawValue, outcome: wrongOutcome, id: id).admittedInlineSaveIssue(for: text) == nil)
            }
            for wrongID: UInt32? in id == nil ? [0, 99] : [nil, 0] {
                let mismatch = try receipt(stage.rawValue, outcome: outcome, id: wrongID)
                try check(mismatch.admittedInlineSaveIssue(for: text) == nil)
                try check(mismatch.retainableInlineSaveAcknowledgement(for: text) == nil)
            }
        }
        let proven = try receipt("readback_unconfirmed", outcome: "needs_review", id: 403)
        let legacy = try receipt(nil, outcome: "needs_review", id: 403)
        try check(legacy.admittedInlineSaveIssue(for: text) == nil && legacy.retainableInlineSaveAcknowledgement(for: link) == 403)
        for invalid: Any in ["unrecognized", 42, ["raw": "private"], NSNull()] {
            let malformed = try receipt(invalid, outcome: "needs_review", id: 403)
            try check(malformed.outcome == .needsReview && malformed.admittedInlineSaveIssue(for: text) == nil)
            try check(malformed.retainableInlineSaveAcknowledgement(for: text) == nil)
        }
        for extra: [String: Any] in [
            ["tagResults": []], ["deleteResults": []], ["noteSaveIssue": "readback_unconfirmed"],
            ["noteSaveIssue": ["unsupported": "do not expose"]]
        ] {
            let conflicting = try receipt("readback_unconfirmed", outcome: "needs_review", id: 403, extra: extra)
            try check(conflicting.admittedInlineSaveIssue(for: link) == nil)
            try check(conflicting.retainableInlineSaveAcknowledgement(for: link) == nil)
            try check(receipt(nil, outcome: "needs_review", id: 403, extra: extra)
                .retainableInlineSaveAcknowledgement(for: link) == nil)
        }

        let account = "fixture-inline-favorite-ack"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-inline-favorite-ack-other", directory: folder)
        let pending = try cache.begin(.saveText("fixture"))
        let wrongLeaseOperation = CloudFavoritesCache.Review(operation: UUID(), kind: text, target: nil)
        try check(cache.recordInlineSaveAcknowledgement(pending,
            receipt: receipt("registration_unconfirmed", outcome: "needs_review", id: 403)) == nil)
        try check(cache.load().pending == pending && cache.load().pending?.acknowledgedSaveID == nil)
        do {
            _ = try cache.recordInlineSaveAcknowledgement(wrongLeaseOperation, receipt: proven)
            preconditionFailure("Receipt for a different operation must not become a durable acknowledgement")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try other.recordInlineSaveAcknowledgement(pending, receipt: proven)
            preconditionFailure("Acknowledgements cannot cross account journals")
        } catch CloudFavoritesCache.Issue.changed {}
        var forged = pending
        forged.acknowledgedID = 403
        do {
            _ = try cache.recordInlineSaveAcknowledgement(forged, receipt: proven)
            preconditionFailure("A caller's claimed persisted ID is not proof")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(cache.recordInlineSaveAcknowledgement(pending, receipt: proven) == 403)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let stamped = try reopened.load().pending!
        try check(stamped.operation == pending.operation && stamped.kind == text && stamped.acknowledgedSaveID == 403)
        try check(reopened.recordInlineSaveAcknowledgement(stamped, receipt: proven) == 403)
        do {
            _ = try reopened.recordInlineSaveAcknowledgement(stamped,
                receipt: receipt("readback_unconfirmed", outcome: "needs_review", id: 404))
            preconditionFailure("A conflicting acknowledgement must not replace the exact ID")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try reopened.begin(.saveText("must not replay"))
            preconditionFailure("Even exact acknowledged IDs do not unlock a second save")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        do {
            try reopened.finish(stamped, receipt: .init(outcome: .accepted, id: 404))
            preconditionFailure("Acknowledge only confirms availability of a scoped ID, not success or any other ID")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(reopened.load().pending == stamped)
        try reopened.acknowledgeUncertainty(stamped)

        let newer = try reopened.begin(.saveLink(title: "fixture", address: "https://example.test/"))
        do {
            _ = try reopened.recordInlineSaveAcknowledgement(pending, receipt: proven)
            preconditionFailure("An old save acknowledgement cannot be reused by another pending operation")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(reopened.recordInlineSaveAcknowledgement(newer, receipt: legacy) == 403)
        let latest = try reopened.load().pending!
        try check(latest.operation == newer.operation && latest.kind == link && latest.acknowledgedSaveID == 403)
    }

    private static func verifyMetadataIndexWorklistResume(_ folder: URL) throws {
        typealias Target = CloudFavoriteTagIndex.Target
        typealias Entry = CloudFavoriteTagIndex.Entry
        let account = "fixture-full-favorite-metadata"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let date: UInt32 = 1_700_000_000
        let budget = 173
        func old(_ id: UInt32, sequence: UInt32? = nil) -> CloudFavorite {
            let wantsTags = id % 3 == 0
            let wantsDate = id % 3 != 0
            return .init(id: id, sequence: sequence ?? (1_000 + id), type: id % 3 == 2 ? 5 : 1,
                         updated: date, deleted: false, title: "原始标题 \(id)", preview: "原始摘要",
                         tags: wantsTags ? nil : [], tagIndexed: wantsTags ? nil : true,
                         createdAt: wantsDate ? nil : date, creationIndexed: wantsDate ? nil : true)
        }
        let oldRows = (1...budget).map { old(UInt32($0)) }
        let alreadyInspected = CloudFavorite(id: 402, sequence: 3, type: 18, updated: date, deleted: false,
            title: "已核对", preview: "", tags: nil, tagIndexed: true, creationIndexed: true,
            noteSearch: .init(rows: [], complete: false))
        let completeNonNote = CloudFavorite(id: 403, sequence: 4, type: 1, updated: date, deleted: false,
            title: "普通收藏无笔记摘要", preview: "", tags: [], tagIndexed: true, createdAt: date, creationIndexed: true)
        let unversioned = item(id: 400, seq: 0)
        let deleted = item(id: 401, seq: 8, deleted: true)
        let initial = try cache.apply(.init(key: "AQ==", more: true,
            changes: Array(oldRows.reversed()) + [unversioned, deleted, alreadyInspected, completeNonNote]), against: cache.load())
        let pending = try cache.begin(.saveText("metadata refresh must not unlock the pending write"))
        var before = try cache.load()
        let all = before.metadataIndexTargets()
        try check(all.map(\.id) == (1...budget).map(UInt32.init) && all.count == before.missingMetadataIndexCount)
        try check(all.allSatisfy { before.needsMetadataIndex($0) })
        try check(before.metadataIndexTargets(only: [172, 3, 8, 400, 401, 402, 403]).map(\.id) == [3, 8, 172])
        try check(before.metadataIndexTargets(only: []).isEmpty)
        try check(!before.needsMetadataIndex(.init(id: 400, sequence: 0)) &&
                  !before.needsMetadataIndex(.init(id: 401, sequence: 8)) &&
                  !before.needsMetadataIndex(.init(id: 402, sequence: 3)) &&
                  !before.needsMetadataIndex(.init(id: 403, sequence: 4)))
        try check(before.tagIndexTargets(excluding: []).map(\.id) == (1...20).map { UInt32($0 * 3) })
        try check(before.tagIndexTargets(excluding: [all[0]], includeCreation: true) ==
                  Array(all.dropFirst().prefix(20)))
        func result(_ target: Target, in snapshot: CloudFavoritesCache.Snapshot) -> Entry {
            let row = snapshot.records[target.id]!
            return .init(id: target.id, sequence: target.sequence, inspected: true, tags: row.tags ?? ["已核对标签"],
                         createdAt: row.createdAt ?? date, creationIndexed: true)
        }
        func fixedSnapshotFields(_ snapshot: CloudFavoritesCache.Snapshot) -> Bool {
            snapshot.account == initial.account && snapshot.key == initial.key && snapshot.more == initial.more &&
                snapshot.updated == initial.updated && snapshot.continuationDigests == initial.continuationDigests &&
                snapshot.pending == pending && snapshot.records[400] == unversioned && snapshot.records[401] == deleted &&
                snapshot.records[402] == alreadyInspected && snapshot.records[403] == completeNonNote
        }

        // Simulate stopping after exactly the old eight 20-record batches.
        // Uninspected and legacy partial replies must still be on the next worklist.
        for page in 0..<8 {
            let first = page * CloudFavoriteTagIndex.batchLimit
            let batch = Array(all[first..<first + CloudFavoriteTagIndex.batchLimit])
            let entries: [Entry] = batch.reversed().map { target in
                if target.id == 7 { return .init(id: target.id, sequence: target.sequence, inspected: false, tags: nil) }
                if target.id == 158 { return .init(id: target.id, sequence: target.sequence, inspected: true, tags: nil) }
                return result(target, in: before)
            }
            before = try cache.applyTagIndex(.init(entries: entries), targets: batch, against: before)
        }
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let saved = try reopened.load()
        try check(saved == before && fixedSnapshotFields(saved))
        let work = saved.metadataIndexTargets()
        let expected = [UInt32(7), 158] + (161...budget).map(UInt32.init)
        try check(work.map(\.id) == expected && saved.missingMetadataIndexCount == expected.count)
        try check(saved.metadataIndexTargets(only: [3, 7, 160, 173, 400, 401]).map(\.id) == [7, 173])
        try check(saved.needsMetadataIndex(.init(id: 7, sequence: 1_007)) &&
                  !saved.needsMetadataIndex(.init(id: 7, sequence: 1_006)) &&
                  !saved.needsMetadataIndex(.init(id: 7, sequence: 1_008)))
        try check(saved.records[7] == initial.records[7] && saved.records[158] == initial.records[158])
        try check(!saved.needsMetadataIndex(.init(id: 3, sequence: 1_003)) &&
                  saved.records[3]?.tags == ["已核对标签"] && saved.records[4]?.favoriteDate == date &&
                  saved.records[5]?.favoriteDate == date)
        for row in oldRows {
            let found = saved.records[row.id]!
            try check(found.id == row.id && found.sequence == row.sequence && found.type == row.type &&
                      found.title == row.title && found.preview == row.preview && found.updated == row.updated && !found.deleted)
        }

        var stale = work.map { result($0, in: saved) }
        stale[0] = .init(id: work[0].id, sequence: work[0].sequence - 1, inspected: true, tags: [])
        do {
            _ = try reopened.applyTagIndex(.init(entries: stale), targets: work, against: saved)
            preconditionFailure("Stale metadata response cannot skip or consume the requested version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(reopened.load() == saved)
        let done = try reopened.applyTagIndex(.init(entries: work.map { result($0, in: saved) }), targets: work, against: saved)
        try check(done.metadataIndexTargets().isEmpty && done.missingMetadataIndexCount == 0 && fixedSnapshotFields(done))
        try check(reopened.load() == done)
        let changed = try reopened.apply(.init(key: "Ag==", more: false, changes: [old(7, sequence: 1_008)]), against: done)
        try check(!changed.needsMetadataIndex(.init(id: 7, sequence: 1_007)))
        try check(changed.needsMetadataIndex(.init(id: 7, sequence: 1_008)) &&
                  changed.metadataIndexTargets() == [.init(id: 7, sequence: 1_008)] && changed.pending == pending)
    }

    private static func verifyCloudFavoriteTagIndex(_ folder: URL) throws {
        let cache = CloudFavoritesCache(account: "fixture-tag-index", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-other-tag-index", directory: folder)
        let decodedLegacy = try JSONDecoder().decode(CloudFavorite.self, from: Data("""
        {"id":1,"sequence":4,"type":1,"updated":1,"deleted":false,"title":"","preview":"hello"}
        """.utf8))
        try check(decodedLegacy.valid && decodedLegacy.tags == nil && decodedLegacy.tagIndexed == nil)
        let initial = try cache.apply(.init(key: "AQ==", more: true, changes: [
            decodedLegacy, item(id: 2, seq: 3), item(id: 5, seq: 1),
            item(id: 3, seq: 0), item(id: 4, seq: 2, deleted: true)
        ]), against: cache.load())
        let targets = initial.tagIndexTargets(excluding: [])
        try check(targets.map(\.id) == [1, 2, 5] && initial.missingTagIndexCount == 3)
        try check(initial.tagIndexTargets(excluding: [targets[0]]).map(\.id) == [2, 5])
        let old = CloudFavoriteTagIndex.Target(id: 3, sequence: 0)
        let terminal: CloudFavoriteTagIndex = .init(entries: [.init(id: 3, sequence: 0, inspected: false, tags: nil)])
        try check(terminal.matches([old]))
        try check(try cache.applyTagIndex(terminal, targets: [old], against: initial) == initial)
        try check(!CloudFavoriteTagIndex(entries: [.init(id: 3, sequence: 0, inspected: true, tags: [])]).matches([old]))
        try check(!CloudFavoriteTagIndex.validTargets([targets[0], .init(id: targets[0].id, sequence: 2)]))
        try check(!CloudFavoriteTagIndex.validTargets([.init(id: 0, sequence: 1)]))
        try check(!CloudFavoriteTagIndex.validTargets((1...21).map { .init(id: $0, sequence: 1) }))
        let review = try cache.begin(.saveText("pending and preserved"))
        let immediatelyBefore = try cache.load()
        let indexed = try JSONDecoder().decode(CloudFavoriteTagIndex.self, from: Data("""
        {"entries":[{"id":5,"sequence":1,"inspected":true,"tags":[]},
                    {"id":1,"sequence":4,"inspected":true,"tags":["旅行"]},
                    {"id":2,"sequence":3,"inspected":false,"tags":null}]}
        """.utf8))
        try check(indexed.matches(targets) && indexed.matches(Array(targets.reversed())))
        try check(!indexed.matches([.init(id: 1, sequence: 3), targets[1], targets[2]]))
        try check(!indexed.matches(Array(targets.dropFirst())))
        let invalid: [CloudFavoriteTagIndex] = [
            .init(entries: [.init(id: 1, sequence: 4, inspected: false, tags: ["untrusted"])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: [String(repeating: "界", count: 27)])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: [""])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: Array(repeating: "a", count: 13))]),
        ]
        for page in invalid { try check(!page.matches([targets[0]])) }
        try check(CloudFavoriteTagIndex.validTags(["alpha\u{200B}beta", "甲，乙"]))
        try check(!CloudFavoriteTagIndex.validTags(["alpha\u{202E}beta"]) && !CloudFavoriteTagIndex.validTags([" trimmed "]))
        do {
            _ = try cache.applyTagIndex(indexed, targets: targets, against: initial)
            preconditionFailure("An obsolete snapshot cannot alter the tag index")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try other.applyTagIndex(indexed, targets: targets, against: immediatelyBefore)
            preconditionFailure("An index cannot be projected into another account")
        } catch CloudFavoritesCache.Issue.changed {}
        let after = try cache.applyTagIndex(indexed, targets: targets, against: immediatelyBefore)
        try check(after.pending == review && after.key == initial.key && after.more == initial.more &&
                  after.updated == initial.updated && after.records[4] == initial.records[4])
        try check(after.records[1]?.tags == ["旅行"] && after.records[1]?.matchesSearch("旅行") == true)
        try check(after.records[1]?.matchesSearch("hello", exactTag: "旅行") == true)
        try check(after.records[1]?.matchesSearch("hello", exactTag: "旅") == false)
        try check(after.records[1]?.matchesSearch("other", exactTag: "旅行") == false)
        try check(after.records[2]?.matchesSearch("", exactTag: "旅行") == false)
        let manyLabels = (1...30).map { id in
            var favorite = item(id: UInt32(id), seq: 1)
            favorite.tags = ["标签 \(id)", "常见标签"]
            favorite.tagIndexed = true
            return favorite
        }
        let choices = CloudFavorite.tagChoices(in: manyLabels)
        try check(choices.more && choices.labels.count == 24 && Set(choices.labels).count == 24)
        try check(!choices.labels.contains("标签 30") && manyLabels.last?.matchesSearch("标签 30") == true)
        try check(after.records[2]?.tagIndexed == nil && after.records[2]?.tags == nil)
        try check(after.records[5]?.tagIndexed == true && after.records[5]?.tags == [])
        try check(after.missingTagIndexCount == 1 && after.tagIndexTargets(excluding: [targets[1]]).isEmpty)
        try check(try cache.load() == after)
        let inspectedUnknown = CloudFavoriteTagIndex(entries: [.init(id: 2, sequence: 3, inspected: true, tags: nil)])
        let incomplete = try cache.applyTagIndex(inspectedUnknown, targets: [targets[1]], against: after)
        try check(incomplete.records[2]?.tagIndexed == true && incomplete.records[2]?.tags == nil)
        try check(incomplete.missingTagIndexCount == 0)
        var sameVersionEnriched = item(id: 2, seq: 3)
        sameVersionEnriched.tagIndexed = true
        sameVersionEnriched.tags = ["周末"]
        let delta = try cache.apply(.init(key: "Ag==", more: false, changes: [decodedLegacy, sameVersionEnriched]),
                                    against: incomplete)
        try check(delta.records[1]?.tags == ["旅行"] && delta.records[2]?.tags == ["周末"])
        var conflict = sameVersionEnriched
        conflict.tags = ["相同序号的不同标签"]
        do {
            _ = try cache.apply(.init(key: "Aw==", more: false, changes: [conflict]), against: delta)
            preconditionFailure("An indexed tag list cannot conflict on the same version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let tombstone = try cache.apply(.init(key: "Aw==", more: false, changes: [item(id: 1, seq: 5, deleted: true)]),
                                        against: delta)
        try check(tombstone.records[1]?.tags == nil && tombstone.records[1]?.tagIndexed == nil &&
                  tombstone.favorites.allSatisfy { $0.id != 1 } && tombstone.pending == review)
        do {
            _ = try cache.applyTagIndex(.init(entries: [indexed.entries[1]]), targets: [targets[0]], against: tombstone)
            preconditionFailure("A past tag result cannot revive a deleted favorite")
        } catch CloudFavoritesCache.Issue.changed {}
    }

    private static func verifyBatchDeleteSyncConfirmation(_ folder: URL) throws {
        typealias Batch = CloudFavoriteDeleteBatch
        typealias Receipt = CloudFavoriteReceipt
        let base = [item(id: 71, seq: 6), item(id: 72, seq: 8), item(id: 73, seq: 2)]
        let targets = base.map(Batch.Target.init)
        let exhausted = item(id: 75, seq: UInt32.max)
        let account = "fixture-batch-delete-sync"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: account + "-other", directory: folder)
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        func deleted(_ id: UInt32, _ seq: UInt32, marker: Bool? = true) -> CloudFavorite {
            var row = item(id: id, seq: seq, deleted: true)
            row.syncDeletion = marker
            return row
        }
        let first = try cache.apply(.init(key: key(1), more: false, changes: base + [exhausted]), against: cache.load())
        try check(!first.canBatchDelete(.init(exhausted)))
        let impossible = Batch(account: account, targets: [targets[0], .init(exhausted)])!
        do {
            _ = try cache.begin(.deleteBatch(impossible))
            preconditionFailure("A newly reviewed batch cannot include an exhausted sequence")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let legacyMax = CloudFavoritesCache.Review(operation: UUID(), kind: "delete_batch", target: nil,
                                                   deleteTargets: impossible.targets)
        try check(legacyMax.valid && legacyMax.batchDeleteSyncTargets == nil)
        try check(cache.load() == first)
        let command = CloudFavoriteCommand.deleteBatch(Batch(account: account, targets: targets)!)
        let review = try cache.begin(command)
        try check(review.verifiesBatchDeletion == true && review.batchDeleteAcknowledgedIDs == nil &&
                  review.batchDeleteSyncTargets == targets)
        let pending = try cache.load()
        try check(pending.confirmedBatchDeletionIDs(targets).isEmpty)
        for invalid: [UInt32] in [[], [0], [71, 71], [73, 71], [71, 75]] {
            var forged = review
            forged.batchDeleteAcknowledgedIDs = invalid
            try check(!forged.valid && forged.batchDeleteSyncTargets == nil)
        }
        let result: [Batch.DeletionResult] = [.init(id: 71, deleted: true), .init(id: 72, deleted: false), .init(id: 73, deleted: true)]
        let receipt = Receipt(outcome: .accepted, id: nil, deleteResults: result)
        let reversed = Receipt(outcome: .accepted, id: nil, deleteResults: Array(result.reversed()))
        let extra = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":71,"deleted":true},{"id":72,"deleted":false},{"id":73,"deleted":true}],"noteSaveIssue":null}"#.utf8))
        for invalid in [
            reversed, extra, Receipt(outcome: .accepted, id: 71, deleteResults: result),
            .init(outcome: .needsReview, id: nil, deleteResults: result),
            .init(outcome: .accepted, id: nil, deleteResults: result.map { .init(id: $0.id, deleted: false) }),
            .init(outcome: .accepted, id: nil, deleteResults: Array(result.prefix(2)))
        ] {
            do {
                try cache.recordBatchDeleteAcknowledgement(review, receipt: invalid)
                preconditionFailure("No malformed or nonpositive receipt may narrow the proof scope")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            try check(cache.load() == pending)
        }
        do {
            try other.recordBatchDeleteAcknowledgement(review, receipt: receipt)
            preconditionFailure("The durable batch proof must not cross accounts")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            try cache.finish(review, receipt: receipt)
            preconditionFailure("A positive batch receipt is not a confirmed sync deletion")
        } catch CloudFavoritesCache.Issue.changed {}

        try cache.recordBatchDeleteAcknowledgement(review, receipt: receipt)
        let stamped = try cache.load()
        let accepted = stamped.pending!
        let affirmative = [targets[0], targets[2]]
        try check(accepted.batchDeleteAcknowledgedIDs == [71, 73] && accepted.batchDeleteSyncTargets == affirmative)
        try check(stamped.key == pending.key && stamped.updated == pending.updated && stamped.more == pending.more &&
                  stamped.records == pending.records && stamped.batchDeleteWatermarks == nil)
        try cache.recordBatchDeleteAcknowledgement(accepted, receipt: receipt)
        do {
            try cache.recordBatchDeleteAcknowledgement(accepted, receipt: .init(outcome: .accepted, id: nil,
                deleteResults: [.init(id: 71, deleted: false), .init(id: 72, deleted: true), .init(id: 73, deleted: true)]))
            preconditionFailure("A competing acknowledgement may not expand or replace the stamped subset")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            try cache.finish(accepted, receipt: .init(outcome: .notSubmitted, id: nil))
            preconditionFailure("A contradictory late failure cannot discard a confirmed acknowledgement")
        } catch CloudFavoritesCache.Issue.invalidPage {}

        let p1 = try cache.apply(.init(key: key(2), more: true, changes: [
            deleted(71, 7), deleted(73, 3, marker: nil), deleted(90, 12)
        ]), against: stamped)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        try check(reopened.load() == p1 && p1.pending == accepted && p1.confirmedBatchDeletionIDs(affirmative) == [71])
        let p2 = try reopened.apply(.init(key: key(3), more: true, changes: [item(id: 71, seq: 8)]), against: p1)
        try check(p2.pending == accepted && p2.confirmedBatchDeletionIDs(affirmative).isEmpty)
        let p3 = try reopened.apply(.init(key: key(4), more: true, changes: [deleted(71, 7), deleted(73, 3)]), against: p2)
        try check(p3.pending == accepted && p3.confirmedBatchDeletionIDs(affirmative) == [73])
        let done = try reopened.apply(.init(key: key(5), more: false, changes: [deleted(71, 9)]), against: p3)
        try check(done.pending == nil && done.confirmedBatchDeletionIDs(affirmative) == [71, 73])
        try check(done.batchDeleteWatermarks == [71: 6, 73: 2] && done.records[72] == base[1])
        try check(done.canBatchDelete(targets[1]) && !done.canBatchDelete(targets[0]) && !done.canBatchDelete(targets[2]))
        try check(reopened.load() == done && done.key == key(5) && !done.more)

        // First unacknowledged run: a proof for only one row cannot resolve
        // all original targets, even if the receipt never comes back.
        let unknownAccount = account + "-unknown"
        let unknown = CloudFavoritesCache(account: unknownAccount, directory: folder)
        _ = try unknown.apply(.init(key: key(1), more: false, changes: base), against: unknown.load())
        let noAck = try unknown.begin(.deleteBatch(Batch(account: unknownAccount, targets: targets)!))
        let unknownP1 = try unknown.apply(.init(key: key(2), more: false, changes: [deleted(71, 7)]), against: unknown.load())
        try check(unknownP1.pending == noAck && unknownP1.confirmedBatchDeletionIDs(targets) == [71])
        let unknownP2 = try unknown.apply(.init(key: key(3), more: true, changes: [deleted(72, 8), deleted(73, 3)]),
                                         against: unknownP1)
        try check(unknownP2.pending == noAck && unknownP2.confirmedBatchDeletionIDs(targets) == [71, 73])
        let unknownDone = try unknown.apply(.init(key: key(4), more: false, changes: [deleted(72, 9)]), against: unknownP2)
        try check(unknownDone.pending == nil && unknownDone.batchDeleteWatermarks == [71: 6, 72: 8, 73: 2])

        // If scope is narrowed after an earlier proof, the cached tombstone
        // and an unmarked detail alone still do not release the new scope.
        let cachedAccount = account + "-cached-proof"
        let onlyCached = CloudFavoritesCache(account: cachedAccount, directory: folder)
        _ = try onlyCached.apply(.init(key: key(1), more: false, changes: base), against: onlyCached.load())
        let beforeAck = try onlyCached.begin(.deleteBatch(Batch(account: cachedAccount, targets: targets)!))
        _ = try onlyCached.apply(.init(key: key(2), more: false, changes: [deleted(71, 7)]), against: onlyCached.load())
        try onlyCached.recordBatchDeleteAcknowledgement(beforeAck, receipt: .init(outcome: .accepted, id: nil,
            deleteResults: [.init(id: 71, deleted: true), .init(id: 72, deleted: false), .init(id: 73, deleted: false)]))
        let scopeNarrowed = try onlyCached.load()
        let noProof = try onlyCached.apply(.init(key: key(3), more: false, changes: [
            deleted(71, 7, marker: nil), deleted(72, 9)
        ]), against: scopeNarrowed)
        try check(noProof.pending == scopeNarrowed.pending && noProof.confirmedBatchDeletionIDs([targets[0]]) == [71])
        let observed = try onlyCached.apply(.init(key: key(4), more: false, changes: [deleted(71, 7)]), against: noProof)
        try check(observed.pending == nil && observed.batchDeleteWatermarks == [71: 6])

        let legacyDirectory = folder.appendingPathComponent("legacy-batch-delete-sync", isDirectory: true)
        let legacy = CloudFavoritesCache(account: account + "-legacy", directory: legacyDirectory)
        var initialLegacy = try legacy.apply(.init(key: key(1), more: false, changes: base), against: legacy.load())
        let old = CloudFavoritesCache.Review(operation: UUID(), kind: "delete_batch", target: nil, deleteTargets: targets)
        initialLegacy.pending = old
        let files = try FileManager.default.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        try JSONEncoder().encode(initialLegacy).write(to: files[0], options: .atomic)
        let readLegacy = try legacy.load()
        try check(readLegacy.pending?.verifiesBatchDeletion == nil && readLegacy.pending?.batchDeleteSyncTargets == nil)
        let legacySync = try legacy.apply(.init(key: key(2), more: false, changes: [
            deleted(71, 7), deleted(72, 9), deleted(73, 3)
        ]), against: readLegacy)
        try check(legacySync.pending == old)
        try legacy.finish(old, receipt: reversed)
        try check(legacy.load().pending == nil && legacy.load().batchDeleteWatermarks == [71: 6, 73: 2])
    }

    static func verifyBatchDelete(_ folder: URL) throws {
        typealias Batch = CloudFavoriteDeleteBatch
        typealias Receipt = CloudFavoriteReceipt
        let mine = CloudFavoritesCache(account: "fixture-batch-delete", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-batch-other", directory: folder)
        let empty = try mine.load()
        let items = [item(id: 1, seq: 4), item(id: 2, seq: 8), item(id: 3, seq: 2),
                     item(id: 4, seq: 5, deleted: true), item(id: 5, seq: 0)]
        let started = try mine.apply(.init(key: "AQ==", more: false, changes: items), against: empty)
        let one = Batch.Target(items[0])
        let two = Batch.Target(items[1])
        let three = Batch.Target(items[2])
        let batch = Batch(account: mine.account, targets: [two, one])!
        let all = (1...11).map { Batch.Target(id: UInt32($0), sequence: 1) }
        try check(batch.targets == [one, two])
        try check(Batch(account: mine.account, targets: []) == nil)
        try check(Batch(account: mine.account, targets: [one]) == nil)
        try check(Batch(account: mine.account, targets: [one, one]) == nil)
        try check(Batch(account: mine.account, targets: Array(all.prefix(10))) != nil)
        try check(Batch(account: mine.account, targets: all) == nil)
        try check(Batch(account: mine.account, targets: [one, .init(id: 0, sequence: 1)]) == nil)
        try check(Batch(account: mine.account, targets: [one, .init(items[4])]) == nil)
        try check(!started.canBatchDelete(.init(items[3])))

        let command = CloudFavoriteCommand.deleteBatch(batch)
        let op = UUID()
        let payload = command.payload(operation: op)
        try check(command.scopedAccount == mine.account)
        try check(Set(payload.keys) == ["kind", "operation", "targets"])
        try check(payload["kind"] as? String == "delete_batch")
        try check((payload["targets"] as? [[String: UInt32]]) == [["id": 1, "sequence": 4], ["id": 2, "sequence": 8]])
        do { _ = try other.begin(command); preconditionFailure("cross-account batch") }
        catch CloudFavoritesCache.Issue.changed {}
        for stale in [Batch.Target(id: 1, sequence: 3), Batch.Target(id: 1, sequence: 5),
                      Batch.Target(id: 4, sequence: 5), Batch.Target(id: 6, sequence: 1)] {
            do {
                _ = try mine.begin(.deleteBatch(Batch(account: mine.account, targets: [stale, two])!))
                preconditionFailure("stale, tombstoned or missing target")
            } catch CloudFavoritesCache.Issue.changed {}
        }
        let review = try mine.begin(command)
        let reopened = CloudFavoritesCache(account: mine.account, directory: folder)
        let pending = try reopened.load()
        try check(pending.pending == review && review.target == nil && review.deleteTargets == [one, two])
        try check(try other.load().pending == nil)
        do { _ = try reopened.begin(command); preconditionFailure("must not replay pending") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try reopened.finish(review); preconditionFailure("batch cannot clear without a receipt") }
        catch CloudFavoritesCache.Issue.changed {}

        let yes = Batch.DeletionResult(id: one.id, deleted: true)
        let no = Batch.DeletionResult(id: two.id, deleted: false)
        let wrong = Batch.DeletionResult(id: three.id, deleted: true)
        for invalid in [
            Receipt(outcome: .accepted, id: nil), Receipt(outcome: .accepted, id: nil, deleteResults: [yes]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [yes, yes]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [no, wrong]),
            Receipt(outcome: .accepted, id: one.id, deleteResults: [yes, no]),
            Receipt(outcome: .rejected, id: nil, deleteResults: [yes, no]),
            Receipt(outcome: .notSubmitted, id: nil, deleteResults: []),
        ] {
            do { try reopened.finish(review, receipt: invalid); preconditionFailure("malformed receipt clears journal") }
            catch CloudFavoritesCache.Issue.invalidPage {}
            try check(try reopened.load() == pending)
        }
        do {
            _ = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":1,"deleted":0}]}"#.utf8))
            preconditionFailure("deletion status must be an actual Bool")
        } catch is DecodingError {}
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":2,"deleted":false},{"id":1,"deleted":true}]}"#.utf8))
        try check(receipt.deleteResults == [no, yes])
        do {
            try reopened.recordBatchDeleteAcknowledgement(review, receipt: receipt)
            preconditionFailure("Fresh batch acknowledgements must keep the requested order")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let ordered = Receipt(outcome: .accepted, id: nil, deleteResults: [yes, no])
        try reopened.recordBatchDeleteAcknowledgement(review, receipt: ordered)
        let reviewedAfterAck = try reopened.load().pending!
        try check(reviewedAfterAck.batchDeleteAcknowledgedIDs == [one.id] && reviewedAfterAck.batchDeleteSyncTargets == [one])
        try reopened.acknowledgeUncertainty(reviewedAfterAck)
        let partial = try reopened.load()
        try check(partial.pending == nil && partial.records == started.records && partial.key == started.key)
        try check(partial.batchDeleteWatermarks == [1:4])
        try check(!partial.canBatchDelete(one) && partial.canBatchDelete(two))
        do {
            _ = try reopened.begin(.delete(id: one.id, sequence: one.sequence))
            preconditionFailure("Accepted batch version cannot be replayed through single deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        let previouslyRefused = try reopened.begin(.delete(id: two.id, sequence: two.sequence))
        try reopened.finish(previouslyRefused, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)

        let remaining = Batch(account: mine.account, targets: [three, two])!
        let failed = try reopened.begin(.deleteBatch(remaining))
        try reopened.finish(failed, receipt: .init(outcome: .accepted, id: nil, deleteResults:
            [no, .init(id: three.id, deleted: false)]))
        try check(reopened.load() == partial)
        let notSubmitted = try reopened.begin(.deleteBatch(remaining))
        try reopened.finish(notSubmitted, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)
        let uncertain = try reopened.begin(.deleteBatch(remaining))
        do {
            try reopened.finish(uncertain, receipt: .init(outcome: .needsReview, id: nil))
            preconditionFailure("uncertain must retain exact target versions")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(mine.load().pending?.deleteTargets == remaining.targets)
        try mine.acknowledgeUncertainty(uncertain)
        let acknowledged = try reopened.load()
        try check(acknowledged.pending == nil && acknowledged.batchDeleteWatermarks == [1:4, 2:8, 3:2])
        try check(acknowledged.records == started.records && acknowledged.key == started.key)
        do { _ = try mine.begin(.deleteBatch(remaining)); preconditionFailure("same acknowledged versions must not replay") }
        catch CloudFavoritesCache.Issue.changed {}
        let next = try mine.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 1, seq: 5, deleted: true), item(id: 2, seq: 9), item(id: 3, seq: 3),
        ]), against: acknowledged)
        try check(!next.favorites.contains(where: { $0.id == one.id }))
        try check(next.canBatchDelete(.init(id: 2, sequence: 9)) && next.canBatchDelete(.init(id: 3, sequence: 3)))
        let newerSingle = try reopened.begin(.delete(id: two.id, sequence: 9))
        try check(newerSingle.singleDeleteTarget == .init(id: two.id, sequence: 9))
        try reopened.finish(newerSingle, receipt: .init(outcome: .notSubmitted, id: nil))
    }

    static func verifyBatchTags(_ folder: URL) throws {
        typealias Batch = CloudFavoriteTagBatch
        typealias Receipt = CloudFavoriteReceipt
        let cache = CloudFavoritesCache(account: "fixture-batch-tags", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-batch-tags-other", directory: folder)
        let initial = try cache.apply(.init(key: "AQ==", more: false, changes: [
            item(id: 1, seq: 5), item(id: 2, seq: 7), item(id: 3, seq: 10),
            item(id: 4, seq: 2, deleted: true), item(id: 5, seq: 0),
        ]), against: cache.load())
        let one = Batch.Target(id: 1, sequence: 5)
        let two = Batch.Target(id: 2, sequence: 7)
        let three = Batch.Target(id: 3, sequence: 10)
        let proposed = "private proposed label"
        let batch = Batch(account: cache.account, targets: [two, one], tags: ["  " + proposed, "e\u{301}", "é", proposed])!
        try check(batch.targets == [one, two] && batch.tags == [proposed, "é"])
        try check(batch.tags[1].utf8.elementsEqual("é".utf8))
        for invalid in [[], ["  "], ["a\tb"], ["a\nb"], ["a,b"], ["a,\u{301}b"], ["a，b"], ["a\u{202e}b"],
                        ["a\u{206a}b"], ["a\u{feff}b"], [String(repeating: "倍", count: 27)], (1...13).map { "tag\($0)" }] {
            try check(Batch.normalizedTags(invalid) == nil)
        }
        try check(Batch.normalizedTags([String(repeating: "a", count: 80)]) != nil)
        try check(Batch(account: cache.account, targets: [one, one], tags: ["a"]) == nil)
        try check(initial.tagIndexTargets(excluding: [], only: [2, 4, 5]) == [.init(id: 2, sequence: 7)])
        try check(initial.tagIndexTargets(excluding: [.init(id: 2, sequence: 7)], only: [2, 4, 5]).isEmpty)
        let command = CloudFavoriteCommand.addTagsBatch(batch)
        let payload = command.payload(operation: UUID())
        try check(Set(payload.keys) == ["kind", "operation", "targets", "tags"])
        try check(payload["kind"] as? String == "add_tags_batch")
        try check(payload["targets"] as? [[String: UInt32]] == [["id": 1, "sequence": 5], ["id": 2, "sequence": 7]])
        try check(payload["tags"] as? [String] == [proposed, "é"])
        do { _ = try other.begin(command); preconditionFailure("cross-account tag batch") }
        catch CloudFavoritesCache.Issue.changed {}
        for stale in [Batch.Target(id: 1, sequence: 4), Batch.Target(id: 1, sequence: 6),
                      Batch.Target(id: 4, sequence: 2), Batch.Target(id: 6, sequence: 1)] {
            do {
                _ = try cache.begin(.addTagsBatch(Batch(account: cache.account, targets: [stale, two], tags: ["a"])!))
                preconditionFailure("a batch cannot target stale, tombstoned or missing rows")
            } catch CloudFavoritesCache.Issue.changed {}
        }
        let review = try cache.begin(command)
        let reopened = CloudFavoritesCache(account: cache.account, directory: folder)
        let pending = try reopened.load()
        let journal = String(decoding: try JSONEncoder().encode(review), as: UTF8.self)
        try check(pending.pending == review && review.tagTargets == [one, two] && review.deleteTargets == nil)
        try check(!journal.contains(proposed) && !journal.contains("tagResults"))
        do { _ = try reopened.begin(command); preconditionFailure("tag batch replay") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try reopened.finish(review); preconditionFailure("batch tags require receipt or manual review") }
        catch CloudFavoritesCache.Issue.changed {}

        let confirmed = Batch.TagResult(id: 1, status: .confirmed)
        let unchanged = Batch.TagResult(id: 2, status: .unchanged)
        let unknown = Batch.TagResult(id: 2, status: .needsReview)
        let wrong = Batch.TagResult(id: 3, status: .rejected)
        for invalid in [
            Receipt(outcome: .accepted, id: nil), Receipt(outcome: .accepted, id: nil, tagResults: [confirmed]),
            Receipt(outcome: .accepted, id: nil, tagResults: [confirmed, confirmed]),
            Receipt(outcome: .accepted, id: nil, tagResults: [unchanged, wrong]),
            Receipt(outcome: .accepted, id: nil, tagResults: [confirmed, unknown]),
            Receipt(outcome: .accepted, id: one.id, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [], tagResults: [confirmed, unchanged]),
            Receipt(outcome: .notSubmitted, id: nil, tagResults: []),
            Receipt(outcome: .rejected, id: nil, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .needsReview, id: nil, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .needsReview, id: nil, tagResults: [unknown, wrong]),
        ] {
            do { try reopened.finish(review, receipt: invalid); preconditionFailure("malformed batch tag receipt unlocks") }
            catch CloudFavoritesCache.Issue.invalidPage {}
            try check(reopened.load() == pending)
        }
        let uncertain = Receipt(outcome: .needsReview, id: nil, tagResults: [unknown, confirmed])
        try check(Batch.validUncertainty(uncertain, targets: batch.targets))
        try check(Batch.validUncertainty(.init(outcome: .needsReview, id: nil), targets: batch.targets))
        do { try reopened.finish(review, receipt: uncertain); preconditionFailure("uncertain may report known statuses but remain pending") }
        catch CloudFavoritesCache.Issue.changed {}
        try check(reopened.load() == pending)
        let positive = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"tagResults":[{"id":2,"status":"unchanged"},{"id":1,"status":"confirmed"}]}"#.utf8))
        try check(positive.tagResults == [unchanged, confirmed])
        do {
            _ = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"tagResults":[{"id":2,"status":"probably"}]}"#.utf8))
            preconditionFailure("unknown tag status must not convert to success")
        } catch is DecodingError {}
        try reopened.finish(review, receipt: positive)
        let partial = try reopened.load()
        try check(partial.pending == nil && partial.records == initial.records && partial.key == initial.key)
        try check(partial.batchTagWatermarks == [1:5] && partial.batchDeleteWatermarks == nil)
        try check(!partial.canBatchTag(one) && partial.canBatchTag(two) && partial.canBatchDelete(one))
        let remaining = CloudFavoriteCommand.addTagsBatch(Batch(account: cache.account, targets: [two, three], tags: ["fresh"])!)
        let noWrite = try reopened.begin(remaining)
        try reopened.finish(noWrite, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)
        let unresolved = try reopened.begin(remaining)
        try cache.acknowledgeUncertainty(unresolved)
        let acknowledged = try reopened.load()
        try check(acknowledged.pending == nil && acknowledged.batchTagWatermarks == [1:5, 2:7, 3:10])
        try check(acknowledged.records == initial.records && acknowledged.key == initial.key)
        do { _ = try reopened.begin(remaining); preconditionFailure("acknowledged uncertain tag versions cannot replay") }
        catch CloudFavoritesCache.Issue.changed {}
        let refreshed = try reopened.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 2, seq: 8), item(id: 3, seq: 11),
        ]), against: acknowledged)
        try check(refreshed.canBatchTag(.init(id: 2, sequence: 8)) && refreshed.canBatchTag(.init(id: 3, sequence: 11)))
    }

    static func item(id: UInt32, seq: UInt32, deleted: Bool = false, note: String = "hello") -> CloudFavorite {
        .init(id: id, sequence: seq, type: 1, updated: 1, deleted: deleted,
              title: "", preview: deleted ? "" : note)
    }

    static func check(_ value: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        let okay = try value()
        precondition(okay, "Unexpected result", line: line)
    }
}
