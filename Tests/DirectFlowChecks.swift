import Foundation

private final class DirectFlowDisk: InboxPersistence {
    private var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@main @MainActor
private enum DirectFlowChecks {
    static func main() async {
        let account = "direct_flow_self"
        let peer = "direct_flow_peer"
        let room = "direct_flow_room@chatroom"
        let store = DemoStore(liveAccount: account, disk: DirectFlowDisk())
        let now = Date.now.timeIntervalSince1970.rounded(.down)
        let unfinished = AttachedVoice(durationMS: nil, protectedPacket: nil, streamState: .pending)
        let voice = ChatMessage(id: "81", threadID: peer, body: "语音", outgoing: false,
                                timestamp: now, attachedVoice: unfinished)
        let stub = ChatMessage(id: "82", threadID: room, body: ApplicationMessageProjection.unsupportedBody,
                               outgoing: false, timestamp: now,
                               applicationMessage: .init(subtype: 40, placeholder: true, expansionPacket: Data([1])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [voice, stub], deferred: [],
                  rosterVersions: [room: 4], announcementVersions: [room: 5],
                  stickerLibraryChanged: true)
        }
        precondition(store.history(peer).isEmpty && store.unread(in: peer) == 0)
        precondition(store.snapshot.syncJournal?.events.contains { $0.message == voice.key } != true)
        precondition(store.snapshot.directory?.rosters[room] == nil)
        precondition(store.snapshot.directory?.rosterRefreshVersions?[room] == 4)
        precondition(store.snapshot.directory?.announcementRefreshVersions?[room] == 5)
        precondition(store.snapshot.stickerRefreshRevision != nil)

        let currentStub = store.history(room).first!
        let wrongCard = ChatMessage(id: "82", threadID: peer, body: "标题", outgoing: false,
                                    timestamp: now, applicationMessage: .init(subtype: 1, placeholder: false))
        precondition(!store.retainExpandedCard(wrongCard, replacing: currentStub))
        let card = ChatMessage(id: "82", threadID: room, body: "标题", outgoing: false,
                               timestamp: now, applicationMessage: .init(subtype: 1, placeholder: false))
        precondition(store.retainExpandedCard(card, replacing: currentStub))

        precondition(store.settlePendingVoices(at: now + 91) == 1)
        precondition(store.history(peer).first?.attachedVoice?.streamState == .incomplete && store.unread(in: peer) == 1)
        precondition(store.snapshot.syncJournal?.events.contains { $0.kind == .messageCommitted && $0.message == voice.key } == true)
        let end = ChatMessage(id: voice.id, threadID: peer, body: "语音", outgoing: false,
                              timestamp: now + 1, attachedVoice: .init(durationMS: 250, protectedPacket: Data([1, 2])))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [end, stub], deferred: [])
        }
        precondition(store.history(peer).count == 1 && store.history(peer).first?.attachedVoice?.durationMS == 250)
        precondition(store.unread(in: peer) == 1 && store.history(room).first?.body == "标题")
        print("Direct flow checks passed: group and sticker hints, exact card replacement and late voice completion.")
    }
}
