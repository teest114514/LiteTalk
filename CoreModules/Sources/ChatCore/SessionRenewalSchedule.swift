import Foundation

/// Operational schedule for proactive 24-hour session renewal (`secautoauth`),
/// aligned with upstream `wechat-core::session_renewal`.
public struct SessionRenewalSchedule: Codable, Equatable, Sendable {
    public static let defaultInterval: TimeInterval = 24 * 60 * 60
    public static let minInterval: TimeInterval = 5 * 60
    public static let firstRetryDelay: TimeInterval = 10 * 60
    public static let maxRetryDelay: TimeInterval = 6 * 60 * 60
    public static let busyRecheckDelay: TimeInterval = 60

    public var issuedAt: TimeInterval
    public var failures: UInt32
    public var retryAt: TimeInterval?

    public init(issuedAt: TimeInterval, failures: UInt32 = 0, retryAt: TimeInterval? = nil) {
        self.issuedAt = issuedAt
        self.failures = failures
        self.retryAt = retryAt
    }

    public static func issued(at now: TimeInterval) -> Self {
        Self(issuedAt: now, failures: 0, retryAt: nil)
    }

    public func dueAt(interval: TimeInterval = defaultInterval) -> TimeInterval {
        retryAt ?? (issuedAt + max(interval, Self.minInterval))
    }

    public func isDue(at now: TimeInterval, interval: TimeInterval = defaultInterval) -> Bool {
        now >= dueAt(interval: interval)
    }

    public static func retryDelay(failures: UInt32) -> TimeInterval {
        let shift = failures <= 1 ? 0 : min(Int(failures - 1), 16)
        return min(firstRetryDelay * Double(1 << shift), maxRetryDelay)
    }

    public mutating func recordSuccess(at now: TimeInterval) {
        issuedAt = now
        failures = 0
        retryAt = nil
    }

    public mutating func recordFailure(at now: TimeInterval) {
        failures = failures == .max ? .max : failures + 1
        retryAt = now + Self.retryDelay(failures: failures)
    }

    public mutating func recordNotSent(at now: TimeInterval) {
        retryAt = now + Self.retryDelay(failures: max(failures, 1))
    }
}
