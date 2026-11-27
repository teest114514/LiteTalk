import Foundation

private final class AutomationDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor
private final class UncertainSend: TextSubmissionDriver {
    let account: String
    init(account: String) { self.account = account }
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { .needsReview }
}

@MainActor
@main
private enum LocalAutomationChecks {
    static func main() async throws {
        let defaultsName = "xiaomei-automation-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let grant = LocalAutomationGrant(defaults: defaults)
        let account = "automation_test"
        let foreign = "other_account"
        let disk = AutomationDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let incoming = ChatMessage(id: "193", threadID: "test_peer", body: "synthetic message",
                                   outgoing: false, timestamp: 1_725_000_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        let outgoing = store.enqueueText("synthetic send", to: incoming.threadID)!
        _ = await store.submitText(outgoing, confirmedRecipient: outgoing.threadID, using: UncertainSend(account: account))
        var loads = 0
        var fenceQueries = 0
        var fenced = false
        var unlocked = true
        func read(_ metric: LocalAutomationMetric, profile: String? = account) throws -> Int {
            try LocalAutomation.read(metric, account: profile, unlocked: unlocked, grant: grant) {
                fenceQueries += 1
                return fenced
            } load: {
                loads += 1
                return disk.data
            }
        }
        fail(.notConfigured) { try read(.unreadMessages, profile: nil) }
        fail(.notAllowed) { try read(.unreadMessages) }
        precondition(loads == 0 && fenceQueries == 0)
        grant.set(true, for: account)
        unlocked = false
        fail(.requiresUnlock) { try read(.unreadMessages) }
        unlocked = true
        fail(.notAllowed) { try read(.unreadMessages, profile: foreign) }
        precondition(loads == 0 && fenceQueries == 0)
        fenced = true
        fail(.notAllowed) { try read(.unreadMessages) }
        precondition(loads == 0 && fenceQueries == 1)
        fenced = false

        let saved = disk.data
        let counts = try LocalAutomationMetric.allCases.map { try read($0) }
        precondition(counts == [1, 1, 1, 0] && disk.data == saved)
        grant.set(true, for: foreign)
        fail(.unavailable) { try read(.unreadMessages, profile: foreign) }
        let page = store.snapshot.syncJournal!.replay()
        precondition(store.acknowledgeSyncEvents(from: page.from, through: page.events.last!.id))
        let countsAfterReview = try LocalAutomationMetric.allCases.map { try read($0) }
        precondition(countsAfterReview == [1, 1, 0, 0])
        var pruned = store.snapshot
        pruned.recordSyncActivity(Array(repeating: .init(kind: .groupUpdated), count: LocalSyncJournal.capacity + 8))
        disk.data = try JSONEncoder().encode(pruned)
        let gap = try read(.prunedSyncEvents)
        precondition(gap == 8)
        grant.set(false, for: account)
        fail(.notAllowed) { try read(.unreadMessages) }
        precondition(grant.allows(foreign))
        print("Local automation checks passed: default denial, unlock, scope, logout fence, read-only counts, replay gap and revocation.")
    }

    private static func fail(_ expected: LocalAutomationError, _ block: () throws -> Int) {
        do { _ = try block(); preconditionFailure("expected rejection") }
        catch { precondition(error as? LocalAutomationError == expected) }
    }
}
