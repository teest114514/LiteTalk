import Foundation

public enum MessageAlertSkip: String {
    case disabled = "DISABLED", beforeForeground = "OUTSIDE-WINDOW", alreadyRead = "READ"
    case muted = "MUTED", reading = "VIEWING", pendingMute = "MUTE-PENDING", unavailable = "UNAVAILABLE"
}

public enum MessageAlertDecision: Equatable {
    case show(MessageKey)
    case skip(MessageAlertSkip)
}

/// Operates on committed rows supplied by the account owner. This policy
/// never owns a session, fetches messages, or delivers notifications itself.
public enum MessageAlertPolicy {
    public static func decide<Row>(_ rows: ReversedCollection<[Row]>, start: Date, now: Date,
                                   unread: Set<MessageKey>,
                                   candidate: (Row) -> (key: MessageKey, date: Date)?,
                                   blocked: (MessageKey) -> MessageAlertSkip?) -> MessageAlertDecision? {
        let notBefore = max(start.addingTimeInterval(-2), now.addingTimeInterval(-120))
        let notAfter = now.addingTimeInterval(10)
        var lastSkip: MessageAlertSkip?
        var outsideWindow = false
        for row in rows {
            guard let entry = candidate(row) else { continue }
            guard entry.date >= notBefore, entry.date <= notAfter else {
                outsideWindow = true
                continue
            }
            if !unread.contains(entry.key) { lastSkip = lastSkip ?? .alreadyRead }
            else if let reason = blocked(entry.key) { lastSkip = lastSkip ?? reason }
            else { return .show(entry.key) }
        }
        return (lastSkip ?? (outsideWindow ? .beforeForeground : nil)).map(MessageAlertDecision.skip)
    }
}
