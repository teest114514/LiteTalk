import Foundation

/// Swift-only timers and native signals share a one-slot stream. The native
/// bit is sticky so a simultaneous timer can never replace a Rust wake.
public final class ForegroundReceiveWake: @unchecked Sendable {
    public let events: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var nativePending = false

    public init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        continuation = pair.continuation
    }

    public func signalFromRust() {
        lock.withLock { nativePending = true }
        signal()
    }

    public func takeNativeSignal() -> Bool {
        lock.withLock {
            let pending = nativePending
            nativePending = false
            return pending
        }
    }

    public func signal() { continuation.yield(()) }
    public func finish() { continuation.finish() }
}

