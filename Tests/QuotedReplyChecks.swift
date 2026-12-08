import Foundation

private final class QuoteDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class QuoteRecorder: TextSubmissionDriver {
    let account = "fixture_self"
    var submissions: [TextSubmission] = []

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        submissions.append(intent)
        return .simulated
    }
}

@MainActor
@main
private enum QuotedReplyChecks {
    static func main() async {
        let disk = QuoteDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let original = ChatMessage(id: "10", threadID: "one", body: "same thread original", outgoing: false,
                                   timestamp: now.timeIntervalSince1970 - 60)
        let foreign = ChatMessage(id: "10", threadID: "two", body: "different thread", outgoing: false,
                                  timestamp: now.timeIntervalSince1970 - 60)
        let group = ChatMessage(id: "12", threadID: "group@chatroom", body: "no bound group sender", outgoing: false,
                                timestamp: now.timeIntervalSince1970 - 60)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original, foreign, group], deferred: [])
        }
        precondition(store.enqueueText("reply", to: "two", quoting: original.key, now: now) == nil)
        precondition(store.quoteOriginal(group.key) == nil)
        let key = store.enqueueText("reply", to: "one", quoting: original.key, now: now)!
        let recorder = QuoteRecorder()
        let ok = await store.submitText(key, confirmedRecipient: "one", using: recorder)
        precondition(ok && recorder.submissions.count == 1)
        precondition(recorder.submissions.first?.quote == store.quoteOriginal(original.key))
        let reopened = DemoStore(liveAccount: "fixture_self", disk: disk)
        let local = reopened.history("one").first { $0.key == key }!
        precondition(reopened.preview(for: local) == .available("10", original.body))
        let awaiting = reopened.enqueueText("later", to: "one", quoting: original.key, now: now)!
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [original.key])
        }
        let blocked = await reopened.submitText(awaiting, confirmedRecipient: "one", using: recorder)
        precondition(!blocked && recorder.submissions.count == 1)
        precondition(reopened.snapshot.messages.first { $0.key == awaiting }?.delivery?.phase == .notSubmitted)
        precondition(reopened.preview(for: local) == .recalled && reopened.quoteOriginal(original.key) == nil)
        let delayedUnclear = reopened.enqueueText("later", to: "two", quoting: foreign.key, now: now)!
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], quoteBlockedThreads: ["two"])
        }
        let uncertain = await reopened.submitText(delayedUnclear, confirmedRecipient: "two", using: recorder)
        precondition(!uncertain && recorder.submissions.count == 1)
        print("Quoted reply checks passed: stored source, thread scope, group identity, restart and recall-before-submit.")
    }
}
