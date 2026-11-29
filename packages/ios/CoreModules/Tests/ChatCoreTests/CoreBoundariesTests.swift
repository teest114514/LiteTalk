import ChatCore
import ChatStorage
import Foundation
import XCTest

final class CoreBoundariesTests: XCTestCase {
    private struct Row: Equatable {
        let key: Int
        var text = ""
    }

    private func rows(_ range: ClosedRange<Int>) -> [Row] { range.map { Row(key: $0) } }

    func testTwentyPagesRemainBoundedAndReversible() {
        var window = TimelineWindow<Row, Int>(id: \.key, ordered: { $0.key < $1.key })
        window.reset(rows(1441...1500), older: true, newer: false)
        for _ in 0..<20 {
            let first = window.rows.first!.key
            window.extend(rows((first - 60)...(first - 1)), direction: .older, more: first > 61)
            XCTAssertTrue(window.rows.contains { $0.key == first })
            window.compact(keeping: first)
            XCTAssertLessThanOrEqual(window.rows.count, 300)
            XCTAssertEqual(window.rows.map(\.key), Array(window.rows.first!.key...window.rows.last!.key))
        }
        XCTAssertTrue(window.hasNewer)
        for _ in 0..<20 where window.hasNewer {
            let last = window.rows.last!.key
            let end = min(last + 60, 1500)
            window.extend(rows((last + 1)...end), direction: .newer, more: end < 1500)
            window.compact(keeping: last)
            XCTAssertTrue(window.rows.contains { $0.key == last })
            XCTAssertEqual(window.rows.map(\.key), Array(window.rows.first!.key...window.rows.last!.key))
        }
        XCTAssertEqual(window.rows.last?.key, 1500)
        XCTAssertFalse(window.hasNewer)
    }

    func testRefreshReplacesRatherThanRepeatsAndDoesNotJumpDetachedWindow() {
        var window = TimelineWindow<Row, Int>(id: \.key, ordered: { $0.key < $1.key })
        window.reset(rows(1...60), older: false, newer: false)
        window.refresh(rows(1...58), latest: [.init(key: 58, text: "modified"), .init(key: 61)],
                       latestHasOlder: true, following: true)
        XCTAssertEqual(window.rows.suffix(2).map(\.text), ["modified", ""])
        XCTAssertEqual(window.rows.count, 59)
        window.refresh(window.rows, latest: rows(80...100), latestHasOlder: true, following: false)
        XCTAssertEqual(window.rows.last?.key, 61)
        XCTAssertTrue(window.hasNewer)
    }

    func testScheduleKeepsWorkPendingUntilCommitAndIgnoresTransportOnlyHints() {
        let instant = ContinuousClock.now
        var schedule = ReceiveSchedule()
        schedule.observe(.reconnecting, messagesPending: false, catchUpPending: false,
                         backlog: false, hasCursor: true, at: instant)
        XCTAssertTrue(schedule.shouldHeartbeat(at: instant, busy: false))
        XCTAssertFalse(schedule.shouldRefresh(at: instant, busy: false))
        schedule.observe(.listening, messagesPending: true, catchUpPending: false,
                         backlog: false, hasCursor: true, at: instant)
        XCTAssertTrue(schedule.liveHintPending)
        schedule.completed(false, at: instant)
        XCTAssertTrue(schedule.pending)
        XCTAssertFalse(schedule.shouldRefresh(at: instant, busy: false))
        schedule.completed(true, at: instant.advanced(by: .seconds(12)))
        XCTAssertFalse(schedule.pending)
        XCTAssertFalse(schedule.liveHintPending)
    }

    func testAlertPolicyUsesEligibleUnreadRowsAndExistingWindow() {
        let now = Date(timeIntervalSince1970: 123_456)
        let a = MessageKey(threadID: "fixture", serverOrLocalID: "1")
        let b = MessageKey(threadID: "muted", serverOrLocalID: "2")
        let rows = [(a, now), (b, now)].reversed()
        XCTAssertEqual(MessageAlertPolicy.decide(rows, start: now, now: now, unread: [a, b],
                                                 candidate: { $0 }, blocked: { $0 == b ? .muted : nil }),
                       .show(a))
        XCTAssertEqual(MessageAlertPolicy.decide(rows, start: now, now: now, unread: [b],
                                                 candidate: { $0 }, blocked: { _ in .reading }),
                       .skip(.reading))
    }

    func testSQLiteBoundaryRollsBackMessageAndCursorTogether() throws {
        let root = try XCTUnwrap(FileManager.default.temporaryDirectory.path.withCString { realpath($0, nil) })
        defer { free(root) }
        let url = URL(fileURLWithPath: String(cString: root)).appendingPathComponent(UUID().uuidString + ".sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try SQLiteConnection(url.path, create: true)
        try database.exec("CREATE TABLE messages(id INTEGER); CREATE TABLE state(cursor INTEGER); INSERT INTO state VALUES(12);")
        XCTAssertThrowsError(try database.transaction(writing: true) {
            try database.exec("INSERT INTO messages VALUES(1); UPDATE state SET cursor=13;")
            throw InboxError.noSpace
        })
        let check = try database.prepare("SELECT cursor, (SELECT count(*) FROM messages) FROM state")
        XCTAssertTrue(try check.step())
        XCTAssertEqual(check.int(0), 12)
        XCTAssertEqual(check.int(1), 0)
    }
}
