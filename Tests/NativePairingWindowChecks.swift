import Foundation

@main
private enum NativePairingWindowChecks {
    static func main() {
        let start = ContinuousClock.now
        func at(_ seconds: Int) -> ContinuousClock.Instant { start + .seconds(seconds) }
        precondition(NativePairingWindow(scan: nil, approval: 800, now: start) == nil)
        precondition(NativePairingWindow(scan: 241, approval: 800, now: start) == nil)
        precondition(NativePairingWindow(scan: 240, approval: 220, now: start) == nil)
        var flow = NativePairingWindow(scan: 20, approval: 80, now: start)!
        let id = flow.id
        precondition(flow.secondsLeft(at: at(0)) == 20)
        precondition(flow.step(at: at(0), checking: false) == .wait(at(2)))
        precondition(flow.step(at: at(2), checking: false) == .poll)
        flow.transportFailed(at: at(3))
        flow.transportFailed(at: at(5))
        flow.transportFailed(at: at(9))
        precondition(flow.transientFailures == 3 && flow.step(at: at(13), checking: false) == .wait(at(17)))
        precondition(flow.step(at: at(20), checking: true) == .wait(at(20) + .milliseconds(200)))
        precondition(flow.step(at: at(20), checking: false) == .expire)
        precondition(flow.observe(.scanned, remaining: 56, at: at(21)))
        precondition(flow.id == id && flow.secondsLeft(at: at(21)) == 56 && flow.transientFailures == 0)
        precondition(!flow.observe(.waiting, remaining: 219, at: at(24)))
        precondition(flow.observe(.approved, remaining: 900, at: at(25)))
        precondition(flow.step(at: at(25), checking: false) == .wait(at(77)), "Approval must not auto-finish")
        precondition(flow.step(at: at(77), checking: false) == .expire)

        let suspended = NativePairingWindow(scan: 45, approval: 80, now: start)!
        precondition(suspended.canPauseForSceneSuspension(startedOnPhone: true, unlocked: true, allowsLAN: false))
        precondition(!suspended.canPauseForSceneSuspension(startedOnPhone: true, unlocked: false, allowsLAN: false))
        precondition(!suspended.canPauseForSceneSuspension(startedOnPhone: true, unlocked: true, allowsLAN: true))
        precondition(!suspended.canPauseForSceneSuspension(startedOnPhone: false, unlocked: true, allowsLAN: false))
        let beforeSwitch = suspended.pollingID(whileActive: true)
        precondition(beforeSwitch != nil && suspended.pollingID(whileActive: false) == nil)
        precondition(suspended.pollingID(whileActive: true) == beforeSwitch)
        precondition(suspended.secondsLeft(at: at(35)) == 10 && suspended.step(at: at(35), checking: false) == .poll)
        precondition(suspended.secondsLeft(at: at(46)) == 0 && suspended.step(at: at(46), checking: false) == .expire)

        var scannedTooLate = NativePairingWindow(scan: 5, approval: 10, now: start)!
        precondition(!scannedTooLate.observe(.scanned, remaining: 500, at: at(10)))
        precondition(NativePairingWindow(scan: 5, approval: 10, renewals: 4, now: start) == nil)
        var renewable = NativePairingWindow(scan: 5, approval: 45, renewals: 2, now: start)!
        precondition(renewable.observe(.waiting, remaining: 0, at: at(5)), "a pending response can arrive at deadline")
        precondition(renewable.secondsLeft(at: at(5)) == 0 && renewable.step(at: at(5), checking: false) == .poll)
        precondition(renewable.startPoll(at: at(5)))
        precondition(!renewable.startPoll(at: at(6)) && !renewable.observe(.waiting, remaining: 0, at: at(6)))
        precondition(renewable.renewed(scan: 20, approval: 80, remaining: 2, now: at(6)) == nil)
        var replacement = renewable.renewed(scan: 20, approval: 80, remaining: 1, now: at(6))!
        precondition(replacement.id != renewable.id && replacement.generation == 1 &&
                     replacement.renewalsRemaining == 1 && replacement.secondsLeft(at: at(6)) == 20)
        precondition(replacement.step(at: at(6), checking: false) == .wait(at(8)))
        precondition(replacement.observe(.scanned, remaining: 50, at: at(9)))
        precondition(replacement.renewed(scan: 20, approval: 80, remaining: 0, now: at(10)) == nil)
        precondition(replacement.step(at: at(59), checking: false) == .expire)
        var interrupted = NativePairingWindow(scan: 5, approval: 30, renewals: 3, now: start)!
        interrupted.transportFailed(at: at(4))
        precondition(interrupted.step(at: at(5), checking: false) == .expire)
        precondition(interrupted.renewed(scan: 20, approval: 80, remaining: 2, now: at(5)) == nil)
        precondition(NativePairingWindow(deviceApproval: 0, now: start) == nil)
        precondition(NativePairingWindow(deviceApproval: 901, now: start) == nil)
        var approval = NativePairingWindow(deviceApproval: 300, now: start)!
        precondition(approval.stage == .scanned && approval.renewalsRemaining == 0)
        precondition(approval.secondsLeft(at: start) == 300)
        precondition(approval.startPoll(at: at(2)))
        approval.transportFailed(at: at(2))
        precondition(approval.observe(.scanned, remaining: 290, at: at(4)))
        precondition(approval.observe(.approved, remaining: 280, at: at(6)))
        precondition(approval.step(at: at(286), checking: false) == .expire)

        let lan: UInt32 = 0xffff_ff00
        precondition(NativePairingLAN(local: "192.168.1.10", scanner: "192.168.1.11", mask: lan) != nil)
        for invalid in ["192.168.1.10", "192.168.2.11", "192.168.1.0", "192.168.1.255", "192.168.01.11", "8.8.8.8"] {
            precondition(NativePairingLAN(local: "192.168.1.10", scanner: invalid, mask: lan) == nil)
        }
        precondition(NativePairingLAN(local: "192.168.1.10", scanner: "192.168.1.11", mask: 0) == nil)
        print("Native pairing checks passed: QR and no-QR confirmation deadlines, suspension and Wi-Fi scope.")
    }
}
