import Foundation

private final class NoticeDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum SystemNoticeChecks {
    static func main() async {
        let account = "fixture_owner", peer = "fixture_peer"
        let disk = NoticeDisk(), now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = DemoStore(liveAccount: account, disk: disk)
        let text = ChatMessage(id: "2001", threadID: peer, body: "普通消息", outgoing: false,
                               timestamp: now.timeIntervalSince1970)
        let notice = ChatMessage(id: "2002", threadID: peer, body: "系统提示：已加入群聊", outgoing: false,
                                 timestamp: now.timeIntervalSince1970 + 1, systemNoticeType: 10_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [text, notice], deferred: [])
        }
        precondition(store.history(peer) == [text, notice] && store.unread(in: peer) == 1)
        precondition(store.conversationReadBoundary(peer)?.serverID == text.id)
        precondition(store.quoteOriginal(notice.key) == nil && store.quoteOriginal(text.key) != nil)
        precondition(store.copyableChatText(notice) == nil && !LocalConversationReader.replyable(notice))
        precondition(store.enqueueText("reply", to: peer, quoting: notice.key) == nil)
        let info = LocalConversationReader.project(notice, id: "opaque", in: store)
        precondition(info.kind == "system" && info.direction == "system" && info.body == notice.body)
        precondition(store.conversationListing("加入群聊", categories: [], messageLimit: 10)
            .messageHits.map(\.id) == [notice.key])
        let rule = KeywordForwardRule(revision: UUID(), enabledAt: now, forwardAll: true,
                                      words: [], sources: [], targets: ["fixture_receiver"])
        precondition(rule.matches(text, text: text.body, liveSince: now, now: now))
        precondition(!rule.matches(notice, text: notice.body, liveSince: now, now: now))
        let same = DemoStore(liveAccount: account, disk: disk)
        precondition(same.history(peer) == [text, notice])
        await same.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [text, notice], deferred: [])
        }
        precondition(same.history(peer).count == 2 && same.unread(in: peer) == 1)
        var spoof = notice
        spoof.systemNoticeType = 10_002
        let bytesBeforeInvalid = disk.bytes
        await same.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [spoof], deferred: [])
        }
        precondition(same.status == .failed && disk.bytes == bytesBeforeInvalid)
        let xml = ChatMessage(id: "2003", threadID: peer, body: "<sysmsg/>", outgoing: false,
                              timestamp: now.timeIntervalSince1970, systemNoticeType: 11_000)
        precondition(!xml.validSystemNotice)
        print("System notice checks passed: history, search, replay, no sender actions, unread or automatic forwarding.")
    }

    @MainActor
    static func patNoUnreadAndRecallWindowChecks() async {
        let disk = MemoryDisk()
        let account = "self_pat"
        let peer = "peer_pat"
        let store = DemoStore(liveAccount: account, disk: disk)
        let now = Date()
        let incomingPat = ChatMessage(
            id: "9001",
            threadID: peer,
            body: "朋友 拍了拍 我",
            outgoing: false,
            timestamp: now.timeIntervalSince1970,
            systemNoticeType: 10_002,
            patNotice: PatNotice(fromUser: peer, pattedUser: account, template: "", patSuffix: nil),
            countsAsUnread: false,
            recallWindowSeconds: 120
        )
        let outgoingPat = ChatMessage(
            id: "9002",
            threadID: peer,
            body: "我 拍了拍 朋友",
            outgoing: true,
            timestamp: now.timeIntervalSince1970,
            systemNoticeType: 10_002,
            patNotice: PatNotice(fromUser: account, pattedUser: peer, template: "", patSuffix: nil),
            countsAsUnread: false,
            recallWindowSeconds: 120
        )
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incomingPat, outgoingPat], deferred: [])
        }
        precondition(store.unread(in: peer) == 0)
        precondition(store.canRecallPat(outgoingPat.key, now: now.addingTimeInterval(60)))
        precondition(!store.canRecallPat(outgoingPat.key, now: now.addingTimeInterval(121)))
        precondition(!store.canRecallPat(incomingPat.key, now: now))
        store.removeRecalledPat(outgoingPat.key)
        precondition(!store.history(peer).contains(where: { $0.id == outgoingPat.id }))
    }
}
