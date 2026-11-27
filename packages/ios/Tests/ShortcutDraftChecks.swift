import Foundation

private final class DraftDisk: InboxPersistence {
    var bytes: Data?
    var reject = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private final class DraftSender: TextSubmissionDriver {
    let account: String
    var submissions: [TextSubmission] = []
    init(_ account: String) { self.account = account }
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        submissions.append(intent)
        return .needsReview
    }
}

@MainActor
@main
private enum ShortcutDraftChecks {
    static func main() async throws {
        let now = ContinuousClock.now
        let account = "shortcut_fixture"
        let drafts = ShortcutDraftInbox()
        let disk = DraftDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let peers = ["fixture_person", "fixture_backup"]
        let messages = peers.enumerated().map {
            ChatMessage(id: String(720 + $0), threadID: $1, body: "synthetic", outgoing: false,
                        timestamp: 1_727_000_000)
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: messages, deferred: [])
        }
        let before = disk.bytes
        precondition((try? drafts.stage("test", recipient: nil, account: nil, unlocked: true, now: now)) == nil)
        precondition((try? drafts.stage("test", recipient: nil, account: account, unlocked: false, now: now)) == nil)
        precondition((try? drafts.stage("test", recipient: account, account: account, unlocked: true, now: now)) == nil)
        precondition((try? drafts.stage("a\u{0}b", recipient: nil, account: account, unlocked: true, now: now)) == nil)
        precondition((try? drafts.stage(String(repeating: "中", count: 1400), recipient: nil, account: account, unlocked: true, now: now)) == nil)
        precondition(drafts.draft == nil)
        let id = try drafts.stage("  原始草稿 \n", recipient: peers[0], account: account, unlocked: true, now: now)
        let repeated = try drafts.stage("原始草稿", recipient: peers[0], account: account, unlocked: true, now: now.advanced(by: .seconds(10)))
        precondition(id == repeated && drafts.draft?.deadline == now.advanced(by: ShortcutDraftInbox.lifetime))
        precondition((try? drafts.stage("different", recipient: peers[1], account: account, unlocked: true, now: now)) == nil)
        precondition(disk.bytes == before && store.localSendTasks().isEmpty)
        precondition(drafts.review(id, account: account, recipient: peers[1], text: "edited", now: now) == nil)
        precondition(drafts.review(id, account: "other", recipient: peers[0], text: "edited", now: now) == nil)
        precondition(drafts.review(id, account: account, recipient: peers[0].uppercased(), text: "edited", now: now) == nil)
        let review = drafts.review(id, account: account, recipient: peers[0], text: " edited ", now: now)!
        let driver = DraftSender(account)
        let save: (String, String) -> MessageKey? = { store.enqueueText($0, to: $1) }
        precondition(drafts.queue(review, account: account, now: now, permits: { _ in false }, save: save) == nil)
        disk.reject = true
        precondition(drafts.queue(review, account: account, now: now, permits: store.canMessageIdentity, save: save) == nil)
        precondition(drafts.draft?.id == id && store.localSendTasks().isEmpty)
        disk.reject = false
        let key = drafts.queue(review, account: account, now: now, permits: store.canMessageIdentity, save: save)!
        precondition(drafts.draft == nil && store.localSendTasks().first?.phase == .queued && driver.submissions.isEmpty)
        precondition(drafts.queue(review, account: account, now: now, permits: store.canMessageIdentity, save: save) == nil)
        _ = await store.submitText(key, confirmedRecipient: peers[1], using: driver)
        precondition(driver.submissions.isEmpty)
        _ = await store.submitText(key, confirmedRecipient: peers[0], using: driver)
        _ = await store.submitText(key, confirmedRecipient: peers[0], using: driver)
        precondition(driver.submissions.count == 1 && driver.submissions[0].body == "edited")
        precondition(store.localSendTasks().first?.phase == .needsReview)

        let manual = try drafts.stage("choose manually", recipient: nil, account: account, unlocked: true, now: now)
        let selectable = drafts.review(manual, account: account, recipient: peers[1], text: "choose manually", now: now)!
        drafts.cancel(id)
        precondition(drafts.draft?.id == manual)
        let later = now.advanced(by: ShortcutDraftInbox.lifetime)
        precondition(drafts.queue(selectable, account: account, now: later, permits: store.canMessageIdentity, save: save) == nil)
        drafts.expire(manual, now: later)
        precondition(drafts.draft == nil)
        print("Shortcut draft checks passed: private handoff, exact scope, coalescing, expiration, inbox persistence and one submit.")
    }
}
