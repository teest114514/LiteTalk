import Foundation

public enum ReceiveLinkState: String, Decodable, Sendable {
    case starting, listening, reconnecting, polling
}

/// No socket, user session or notification dependency. The account owner
/// applies this schedule and decides when a committed event may be delivered.
public struct ReceiveSchedule {
    public private(set) var pending = false
    public private(set) var quietCatchUp: Bool
    public private(set) var liveHintPending = false
    public private(set) var messageNoticeSince: Date
    private var baselineChecked = false
    public private(set) var previousPushState: ReceiveLinkState?
    private var retryAt: ContinuousClock.Instant?
    private var failureDelay = 12
    private var nextHeartbeatAt: ContinuousClock.Instant?
    private var heartbeatFailureDelay = 5
    public var nextStart: ContinuousClock.Instant?
    public var started = false
    public var liveSince: Date?
    public var needsPushSnapshot = false
    public var snapshotRetryAt: ContinuousClock.Instant?
    public var unregisteredCheckAt: ContinuousClock.Instant?
    public var maintenanceAt: ContinuousClock.Instant?

    public init(catchUpOnReturn: Bool = false, foregroundStartedAt: Date = .now) {
        pending = catchUpOnReturn
        quietCatchUp = catchUpOnReturn
        messageNoticeSince = foregroundStartedAt
    }

    public mutating func observe(_ state: ReceiveLinkState, messagesPending: Bool, catchUpPending: Bool,
                          backlog: Bool, hasCursor: Bool, at now: ContinuousClock.Instant) {
        if catchUpPending || (!hasCursor && !baselineChecked) {
            pending = true
            quietCatchUp = true
        }
        pending = pending || messagesPending || backlog
        // Live-only automation still needs the explicit protocol hint.
        if state == .listening, messagesPending { liveHintPending = true }
        if state == .listening {
            nextHeartbeatAt = nil
            heartbeatFailureDelay = 5
        } else if previousPushState != state || nextHeartbeatAt == nil {
            // Give the initial handshake a chance. A known disconnect can
            // check immediately, but is never itself a message-sync hint.
            nextHeartbeatAt = state == .starting ? now + .seconds(10) : now
        }
        previousPushState = state
    }

    public mutating func resumeExistingLink(at date: Date) {
        pending = true
        quietCatchUp = true
        liveHintPending = false
        messageNoticeSince = date
        liveSince = date
        retryAt = nil
        failureDelay = 12
        needsPushSnapshot = true
        snapshotRetryAt = nil
    }

    public func shouldHeartbeat(at now: ContinuousClock.Instant, busy: Bool) -> Bool {
        !pending && !busy && nextHeartbeatAt.map { now >= $0 } == true
    }

    public enum HeartbeatResult {
        case received(messagesPending: Bool, nextSeconds: Int), notNeeded, busy, failed
    }

    public mutating func completeHeartbeat(_ result: HeartbeatResult, at now: ContinuousClock.Instant) {
        switch result {
        case .received(let messagesPending, let nextSeconds):
            pending = pending || messagesPending
            if messagesPending && !quietCatchUp { liveHintPending = true }
            nextHeartbeatAt = now + .seconds(min(30, max(5, nextSeconds)))
            heartbeatFailureDelay = 5
        case .notNeeded:
            nextHeartbeatAt = now + .seconds(10)
        case .busy:
            nextHeartbeatAt = now + .seconds(1)
        case .failed:
            nextHeartbeatAt = now + .seconds(heartbeatFailureDelay)
            heartbeatFailureDelay = min(60, heartbeatFailureDelay * 2)
        }
    }

    public func shouldRefresh(at now: ContinuousClock.Instant, busy: Bool) -> Bool {
        pending && !busy && (retryAt.map { now >= $0 } ?? true)
    }

    public mutating func scheduleMaintenance(at time: ContinuousClock.Instant) {
        maintenanceAt = min(maintenanceAt ?? time, time)
    }

    /// No fixed status timer: sleep until actual inbox/maintenance work or
    /// until the Rust wake stream delivers something ahead of that deadline.
    public func nextWake(at now: ContinuousClock.Instant, busy: Bool, storageLimited: Bool) -> ContinuousClock.Instant {
        let retryFloor = busy ? now + .seconds(1) : now + .milliseconds(100)
        // Preserve the existing local housekeeping cadence while separating
        // it from actual network reads for messages.
        var result = now + .seconds(20)
        func include(_ instant: ContinuousClock.Instant?) {
            guard let instant else { return }
            result = min(result, max(retryFloor, instant))
        }
        if !started { include(nextStart ?? now) }
        if started, needsPushSnapshot { include(snapshotRetryAt ?? now) }
        if !storageLimited { include(pending ? retryAt ?? now : nextHeartbeatAt) }
        include(unregisteredCheckAt)
        include(maintenanceAt)
        return result
    }

    public mutating func completed(_ committed: Bool, backlog: Bool = false, at now: ContinuousClock.Instant) {
        pending = !committed || backlog
        if committed {
            baselineChecked = true
            liveHintPending = false
        }
        if !pending { quietCatchUp = false }
        retryAt = now.advanced(by: .seconds(committed ? 2 : failureDelay))
        failureDelay = committed ? 12 : min(failureDelay * 2, 60)
    }
}
