import Foundation

@MainActor
private final class DelayedDriver: AccountSessionDriver {
    let expectedAccount = "demo_self"
    var expire = false
    var pendingConfirmation: CheckedContinuation<SessionIdentity, any Error>?
    var immediateIdentity: SessionIdentity?
    var resumeAs: SessionIdentity?

    func begin() async throws -> PairingChallenge {
        .init(id: UUID(), expiresAt: Date().addingTimeInterval(expire ? -1 : 120))
    }

    func confirm(_ challenge: PairingChallenge) async throws -> SessionIdentity {
        if let immediateIdentity { return immediateIdentity }
        return try await withCheckedThrowingContinuation { pendingConfirmation = $0 }
    }

    func resume(_ identity: SessionIdentity) async throws -> SessionIdentity { resumeAs ?? identity }
    func cancel() {}

    func finishConfirmation(as identity: SessionIdentity) {
        pendingConfirmation?.resume(returning: identity)
        pendingConfirmation = nil
    }
}

@MainActor
@main
private enum AccountChecks {
    static func main() async {
        let fixture = AccountConnection(driver: FixtureSessionDriver())
        await fixture.begin()?.value
        guard case .awaiting = fixture.phase else { fatalError("test challenge should be ready") }
        await fixture.confirm()?.value
        precondition(fixture.acceptsInbox(account: "demo_self"))
        precondition(!fixture.acceptsInbox(account: "someone_else"))
        fixture.enteredBackground()
        precondition(!fixture.acceptsInbox(account: "demo_self"))
        await fixture.enteredForeground()?.value
        precondition(fixture.acceptsInbox(account: "demo_self"))
        fixture.disconnect()
        precondition(fixture.phase == .idle)

        let ineffectiveCancel = DelayedDriver()
        let session = AccountConnection(driver: ineffectiveCancel)
        await session.begin()?.value
        let abandoned = session.confirm()
        precondition(session.confirm() == nil, "avoid a double confirmation")
        for _ in 0..<100 where ineffectiveCancel.pendingConfirmation == nil { await Task.yield() }
        precondition(ineffectiveCancel.pendingConfirmation != nil)
        session.enteredBackground()
        precondition(session.phase == .idle)
        ineffectiveCancel.finishConfirmation(as: .init(account: "demo_self"))
        await abandoned?.value
        precondition(session.phase == .idle, "a late success must not restore a cancelled session")

        ineffectiveCancel.expire = true
        await session.begin()?.value
        precondition(session.phase == .failed(.expired))
        precondition(session.confirm() == nil)

        ineffectiveCancel.expire = false
        ineffectiveCancel.immediateIdentity = .init(account: "wrong_account")
        await session.begin()?.value
        await session.confirm()?.value
        precondition(session.phase == .failed(.wrongAccount))
        precondition(!session.acceptsInbox(account: "wrong_account"))

        ineffectiveCancel.immediateIdentity = .init(account: "demo_self")
        await session.begin()?.value
        await session.confirm()?.value
        session.enteredBackground()
        ineffectiveCancel.resumeAs = .init(account: "wrong_account")
        await session.enteredForeground()?.value
        precondition(session.phase == .failed(.wrongAccount), "reconnect must keep the original identity")
        print("Account checks passed: approval, double-tap, late cancellation, expiry, foreground restore, wrong-account rejection.")
    }
}
