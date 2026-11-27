import Foundation

private final class RestoreFixtureDisk: InboxPersistence {
    var data: Data?
    var fail = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if fail { throw CocoaError(.fileWriteUnknown) }
        self.data = data
    }
}

@main @MainActor
private enum ForegroundRestoreChecks {
    static func main() {
        var gate = ForegroundReturnRestore()
        precondition(!gate.claim(permitted: true, blockedByLocalWork: false), "never restore before foreground")
        gate.foreground()
        precondition(!gate.claim(permitted: false, blockedByLocalWork: true), "a closing owner does not consume the attempt")
        precondition(gate.claim(permitted: true, blockedByLocalWork: false), "cold foreground can restore")
        precondition(!gate.claim(permitted: true, blockedByLocalWork: false), "no replay or retry")
        gate.clear()
        gate.foreground()
        precondition(!gate.claim(permitted: false, blockedByLocalWork: false), "logout fence or ineligible workspace")
        precondition(!gate.claim(permitted: true, blockedByLocalWork: false))
        gate.foreground()
        gate.clear() // Returning to the background cancels any queued attempt.
        precondition(!gate.claim(permitted: true, blockedByLocalWork: false))
        gate.foreground()
        gate.clear() // Explicit close, logout, forgetting or another workspace.
        precondition(!gate.claim(permitted: true, blockedByLocalWork: false))

        let disk = RestoreFixtureDisk()
        let account = "restore_fixture"
        let store = DemoStore(liveAccount: account, disk: disk)
        let current = String(repeating: "a", count: 64), replacement = String(repeating: "b", count: 64)
        precondition(!store.allowsForegroundRestore(for: current))
        precondition(!store.setForegroundRestore(true, for: "invalid"))
        disk.fail = true
        precondition(!store.setForegroundRestore(true, for: current) && !store.allowsForegroundRestore(for: current))
        disk.fail = false
        precondition(store.setForegroundRestore(true, for: current))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.allowsForegroundRestore(for: current) && !reopened.allowsForegroundRestore(for: replacement))
        precondition(!reopened.setForegroundRestore(false, for: replacement))
        let foreign = DemoStore(liveAccount: "different_fixture", disk: disk)
        precondition(!foreign.allowsForegroundRestore(for: current))
        precondition(reopened.setForegroundRestore(false, for: current) && !reopened.allowsForegroundRestore(for: current))
        print("Foreground restore checks passed: one attempt per activation, cancellation fences, and legacy binding storage.")
    }
}
