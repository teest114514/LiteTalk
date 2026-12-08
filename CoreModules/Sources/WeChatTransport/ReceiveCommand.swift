public struct ReceiveCommand: Encodable, Sendable {
    public enum Action: String, Encodable, Sendable {
        case start = "start_push"
        case heartbeat = "foreground_heartbeat"
    }

    private let action: Action
    private let generation: UInt64
    private let cursor: [UInt8]

    public init(_ action: Action, generation: UInt64, cursor: [UInt8]) {
        self.action = action
        self.generation = generation
        self.cursor = cursor
    }
}
