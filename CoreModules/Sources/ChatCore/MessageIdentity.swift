public struct MessageKey: Codable, Hashable, Sendable {
    public let threadID: String
    public let serverOrLocalID: String

    public init(threadID: String, serverOrLocalID: String) {
        self.threadID = threadID
        self.serverOrLocalID = serverOrLocalID
    }
}

public enum InboxError: Error {
    case invalidPayload, invalidSnapshot, noCursorProgress, overLimit, noSpace, missingDatabase, conflictingReplay
}
