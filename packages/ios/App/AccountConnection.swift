import Foundation
import Observation

/// Coalesce counts while the previous OS update is in flight. A late
/// completion from an old account must never overwrite a queued clear.
@MainActor
final class HomeUnreadBadgeUpdater {
    private let write: (Int) async -> Void
    private var pending: Int?
    private var lastRequested: Int?
    private var running = false

    init(write: @escaping (Int) async -> Void) { self.write = write }

    /// nil leaves the last published badge in place while off foreground.
    func update(_ value: Int?) {
        guard let value else {
            lastRequested = nil // Reassert it on foreground return.
            return
        }
        let count = max(0, value)
        guard lastRequested != count else { return }
        lastRequested = count
        pending = count
        guard !running else { return }
        running = true
        Task {
            while let next = pending {
                pending = nil
                await write(next)
            }
            running = false
        }
    }
}

struct PairingChallenge: Equatable {
    let id: UUID
    let expiresAt: Date
}

struct SessionIdentity: Equatable {
    let account: String
}

enum ConnectionIssue: Error, Equatable {
    case expired, unavailable, wrongAccount

    var title: String {
        switch self {
        case .expired: "确认已过期"
        case .unavailable: "暂时无法连接"
        case .wrongAccount: "确认的账号不匹配"
        }
    }
}

enum ConnectionPhase: Equatable {
    case idle, preparing, awaiting(PairingChallenge), confirming
    case connected(SessionIdentity), suspended(SessionIdentity), reconnecting(SessionIdentity)
    case failed(ConnectionIssue)

    var title: String {
        switch self {
        case .idle: "未连接"
        case .preparing: "正在准备"
        case .awaiting: "等待确认"
        case .confirming: "正在确认"
        case .connected: "会话已连接"
        case .suspended: "会话已暂停"
        case .reconnecting: "正在恢复"
        case .failed(let issue): issue.title
        }
    }
}

enum PhoneWorkspaceEntry: Equatable {
    case offlineDemo, needsAuthorization, inboxUnavailable, liveInbox

    init(provisioned: Bool, connected: Bool, inboxOpen: Bool) {
        if !provisioned { self = .offlineDemo }
        else if !connected { self = .needsAuthorization }
        else if !inboxOpen { self = .inboxUnavailable }
        else { self = .liveInbox }
    }

    var title: String {
        switch self {
        case .offlineDemo: String(localized: "离线演示")
        case .needsAuthorization, .inboxUnavailable, .liveInbox: String(localized: "iPhone 直连")
        }
    }

    var canOpenAfterPairing: Bool { self == .liveInbox }
}

/// At most one bounded restore cycle per activation or network recovery.
/// A closing owner or locked Keychain can defer the cycle.
struct ForegroundReturnRestore {
    private var pending = false

    mutating func foreground() { pending = true }
    mutating func clear() { pending = false }

    mutating func claim(permitted: Bool, blockedByLocalWork: Bool) -> Bool {
        guard pending, !blockedByLocalWork else { return false }
        pending = false
        return permitted
    }
}

enum DirectRestorePolicy {
    static func retryDelay(after attempt: Int, error: String?) -> Duration? {
        guard error == "transport_unavailable" else { return nil }
        switch attempt {
        case 0: return .seconds(2)
        case 1: return .seconds(6)
        default: return nil
        }
    }

    /// Only an explicitly initiated login may advance to a confirmation
    /// push. A foreground reconnect reports the same rejection without a push.
    static func shouldContinueLogin(error: String?, phoneDirect: Bool, userInitiated: Bool) -> Bool {
        userInitiated && recovery(for: error, phoneDirect: phoneDirect) == .confirmOnAnotherDevice
    }

    static func offersManualDeviceApproval(phoneDirect: Bool, discovering: Bool, hasSavedDevice: Bool,
                                          blockedByLogout: Bool) -> Bool {
        phoneDirect && !discovering && hasSavedDevice && !blockedByLogout
    }

    enum Recovery: Equatable { case keep, confirmOnAnotherDevice, scan }

    static func recovery(for error: String?, phoneDirect: Bool) -> Recovery {
        switch error {
        case "vault_missing", "vault_invalid", "saved_device_trust_rejected": return .scan
        case "saved_device_approval_required" where phoneDirect: return .confirmOnAnotherDevice
        case "approval_required" where !phoneDirect: return .scan
        default: return .keep
        }
    }
}

/// The bundled driver is synthetic. A real driver would wait for explicit
/// upstream approval and return only the identity accepted by its native owner.
@MainActor
protocol AccountSessionDriver: AnyObject {
    var expectedAccount: String { get }
    func begin() async throws -> PairingChallenge
    func confirm(_ challenge: PairingChallenge) async throws -> SessionIdentity
    func resume(_ identity: SessionIdentity) async throws -> SessionIdentity
    func cancel()
}

@MainActor
final class FixtureSessionDriver: AccountSessionDriver {
    let expectedAccount = "demo_self"
    private var pending: PairingChallenge?
    private var active: SessionIdentity?

    func begin() async throws -> PairingChallenge {
        try Task.checkCancellation()
        let challenge = PairingChallenge(id: UUID(), expiresAt: Date().addingTimeInterval(90))
        pending = challenge
        return challenge
    }

    func confirm(_ challenge: PairingChallenge) async throws -> SessionIdentity {
        try Task.checkCancellation()
        guard pending == challenge else { throw ConnectionIssue.unavailable }
        pending = nil
        guard challenge.expiresAt > Date() else { throw ConnectionIssue.expired }
        let accepted = SessionIdentity(account: expectedAccount)
        active = accepted
        return accepted
    }

    func resume(_ identity: SessionIdentity) async throws -> SessionIdentity {
        try Task.checkCancellation()
        guard active == identity else { throw ConnectionIssue.wrongAccount }
        return identity
    }

    func cancel() {
        pending = nil
        active = nil
    }
}

@MainActor
@Observable
final class AccountConnection {
    private let driver: any AccountSessionDriver
    private let now: () -> Date
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    private(set) var phase: ConnectionPhase = .idle

    init(driver: any AccountSessionDriver, now: @escaping () -> Date = Date.init) {
        self.driver = driver
        self.now = now
    }

    @discardableResult
    func begin() -> Task<Void, Never>? {
        switch phase {
        case .idle, .failed: break
        default: return nil
        }
        discard()
        phase = .preparing
        let generation = self.generation
        let issued = Task { [weak self, driver] in
            do {
                let challenge = try await driver.begin()
                guard let self, self.isCurrent(generation) else { return }
                guard challenge.expiresAt > self.now() else {
                    self.fail(.expired, generation: generation)
                    return
                }
                self.phase = .awaiting(challenge)
            } catch {
                self?.fail(self?.issue(error) ?? .unavailable, generation: generation)
            }
        }
        operation = issued
        return issued
    }

    @discardableResult
    func confirm() -> Task<Void, Never>? {
        guard case .awaiting(let challenge) = phase else { return nil }
        guard challenge.expiresAt > now() else {
            fail(.expired, generation: generation)
            return nil
        }
        phase = .confirming
        let generation = self.generation
        let issued = Task { [weak self, driver] in
            do {
                let identity = try await driver.confirm(challenge)
                guard let self, self.isCurrent(generation) else { return }
                self.adopt(identity, generation: generation)
            } catch {
                self?.fail(self?.issue(error) ?? .unavailable, generation: generation)
            }
        }
        operation = issued
        return issued
    }

    func disconnect() {
        discard()
        phase = .idle
    }

    func enteredBackground() {
        switch phase {
        case .connected(let identity), .reconnecting(let identity):
            invalidate()
            phase = .suspended(identity)
        case .preparing, .awaiting, .confirming:
            disconnect()
        default:
            break
        }
    }

    @discardableResult
    func enteredForeground() -> Task<Void, Never>? {
        guard case .suspended(let identity) = phase else { return nil }
        phase = .reconnecting(identity)
        let generation = self.generation
        let issued = Task { [weak self, driver] in
            do {
                let current = try await driver.resume(identity)
                guard let self, self.isCurrent(generation) else { return }
                guard current == identity else {
                    self.fail(.wrongAccount, generation: generation)
                    return
                }
                self.adopt(current, generation: generation)
            } catch {
                self?.fail(self?.issue(error) ?? .unavailable, generation: generation)
            }
        }
        operation = issued
        return issued
    }

    /// Used before admitting a sync result to an account-specific inbox.
    func acceptsInbox(account: String) -> Bool {
        guard case .connected(let identity) = phase else { return false }
        return identity.account == account
    }

    private func isCurrent(_ nonce: UUID) -> Bool {
        generation == nonce && !Task.isCancelled
    }

    private func adopt(_ identity: SessionIdentity, generation: UUID) {
        guard identity.account == driver.expectedAccount else {
            fail(.wrongAccount, generation: generation)
            return
        }
        phase = .connected(identity)
    }

    private func issue(_ error: any Error) -> ConnectionIssue {
        (error as? ConnectionIssue) ?? .unavailable
    }

    private func fail(_ issue: ConnectionIssue, generation: UUID) {
        guard isCurrent(generation) else { return }
        discard()
        phase = .failed(issue)
    }

    private func invalidate() {
        generation = UUID()
        operation?.cancel()
        operation = nil
    }

    private func discard() {
        invalidate()
        driver.cancel()
    }
}
