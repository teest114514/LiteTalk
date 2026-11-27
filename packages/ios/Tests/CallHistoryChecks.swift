import Foundation

private final class CallHistoryDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum CallHistoryChecks {
    static func main() async {
        let account = "call_fixture", peer = "fixture_peer"
        let disk = CallHistoryDisk(), clock = Date(timeIntervalSince1970: 1_750_000_000)
        let store = DemoStore(liveAccount: account, disk: disk)
        let call = ChatMessage(id: "1701", threadID: peer, body: CallHistorySummary.title, outgoing: false,
                               timestamp: clock.timeIntervalSince1970, callHistory: .init(detail: "通话时长 00:12"))
        var counterfeit = call
        counterfeit.callHistory = .init(detail: "<relay/>")
        precondition(call.validCallHistory && !counterfeit.validCallHistory)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [call], deferred: [])
        }
        precondition(store.history(peer) == [call] && store.unread(in: peer) == 1)
        let hits = store.conversationListing("00:12", categories: [], messageLimit: 10).messageHits
        precondition(hits.map(\.id) == [call.key])
        precondition(store.conversationReadBoundary(peer)?.serverID == call.id)
        precondition(store.quoteOriginal(call.key) == nil && !LocalConversationReader.replyable(call))
        precondition(store.recallTarget(call.key) == nil && store.copyableChatText(call) == nil)
        let rule = KeywordForwardRule(revision: UUID(), enabledAt: clock, forwardAll: true,
                                      words: [], sources: [], targets: ["fixture_receiver"])
        precondition(!rule.matches(call, text: call.body, liveSince: clock, now: clock))
        let record = LocalConversationReader.project(call, id: "call-preview", in: store)
        precondition(record.kind == "call" && record.direction == "incoming" && record.body.hasSuffix("00:12"))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [call], deferred: [])
        }
        precondition(reopened.history(peer) == [call] && reopened.unread(in: peer) == 1)
        print("Call history checks passed: searchable read-only records, unread/replay, no quoting, replying or forwarding.")
    }
}
