import ChatCore
import Foundation
import XCTest

final class SessionRenewalScheduleTests: XCTestCase {
    func testDueAtAndBoundariesUse24HourDefault() {
        let issued: TimeInterval = 1_750_000_000
        let schedule = SessionRenewalSchedule.issued(at: issued)
        XCTAssertEqual(schedule.dueAt(), issued + 86_400)
        XCTAssertFalse(schedule.isDue(at: issued + 86_399))
        XCTAssertTrue(schedule.isDue(at: issued + 86_400))
        XCTAssertEqual(schedule.dueAt(interval: 30), issued + SessionRenewalSchedule.minInterval)
    }

    func testExponentialFailureBackoffCapsAtSixHours() {
        let expectedMinutes: [Double] = [10, 20, 40, 80, 160, 320, 360, 360]
        for (index, minutes) in expectedMinutes.enumerated() {
            let count = UInt32(index + 1)
            XCTAssertEqual(SessionRenewalSchedule.retryDelay(failures: count), minutes * 60)
        }
    }

    func testRecordFailureAndSuccessUpdateStateAndCodableRoundtrip() throws {
        var schedule = SessionRenewalSchedule.issued(at: 1_000)
        schedule.recordFailure(at: 90_000)
        XCTAssertEqual(schedule.failures, 1)
        XCTAssertEqual(schedule.retryAt, 90_600)
        XCTAssertFalse(schedule.isDue(at: 90_599))
        XCTAssertTrue(schedule.isDue(at: 90_600))

        let encoded = try JSONEncoder().encode(schedule)
        let decoded = try JSONDecoder().decode(SessionRenewalSchedule.self, from: encoded)
        XCTAssertEqual(decoded, schedule)

        schedule.recordSuccess(at: 91_000)
        XCTAssertEqual(schedule.issuedAt, 91_000)
        XCTAssertEqual(schedule.failures, 0)
        XCTAssertNil(schedule.retryAt)
        XCTAssertEqual(schedule.dueAt(), 91_000 + 86_400)
    }

    func testRecordNotSentPreservesFailureCountAndUsesExistingBackoff() {
        var schedule = SessionRenewalSchedule.issued(at: 1_000)
        schedule.recordNotSent(at: 90_000)
        XCTAssertEqual(schedule.failures, 0)
        XCTAssertEqual(schedule.retryAt, 90_000 + 10 * 60)

        schedule.recordFailure(at: 91_000)
        schedule.recordFailure(at: 92_000)
        XCTAssertEqual(schedule.failures, 2)
        XCTAssertEqual(schedule.retryAt, 92_000 + 20 * 60)

        schedule.recordNotSent(at: 94_000)
        XCTAssertEqual(schedule.failures, 2)
        XCTAssertEqual(schedule.retryAt, 94_000 + 20 * 60)
    }

    func testRecordFailureSaturatesAtMaxFailureCount() {
        var schedule = SessionRenewalSchedule(issuedAt: 1_000, failures: .max, retryAt: nil)
        schedule.recordFailure(at: 90_000)
        XCTAssertEqual(schedule.failures, .max)
        XCTAssertEqual(schedule.retryAt, 90_000 + SessionRenewalSchedule.maxRetryDelay)
    }
}
