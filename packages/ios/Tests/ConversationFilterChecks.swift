import Foundation

private final class FilterDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum ConversationFilterChecks {
    static func main() async throws {
        let store = DemoStore(liveAccount: "fixture_owner", disk: FilterDisk())
        let chats = ["friend_one", "test@chatroom", "gh_official", "gh_service", "gh_unresolved", "filehelper"]
        let messages = chats.enumerated().map { index, chat in
            ChatMessage(id: String(1100 + index), threadID: chat,
                        body: index == 1 || index == 3 ? "周末安排" : "本机样本",
                        outgoing: false, timestamp: Double(100 + index))
        }
        let page = SyncPage(cursor: [1], hasMore: false, messages: messages, deferred: [])
        await store.refreshLive(authorized: { true }) { _ in page }
        precondition(store.conversationListing("", categories: []).chats.count == chats.count)
        precondition(store.pendingConversationMetadata() == ["gh_official", "gh_service", "gh_unresolved"])
        precondition(ConversationMetadataPass.batches(store.pendingConversationMetadata()) ==
                     [["gh_official", "gh_service"], ["gh_unresolved"]])
        let catalog = (0..<16).map { "gh_fixture_\($0)" }
        precondition(ConversationMetadataPass.batches(catalog).count == 8)
        precondition(ConversationMetadataPass.batches(catalog).allSatisfy { $0.count == 2 })
        precondition(ConversationMetadataPass.batches(catalog + ["gh_last"]).isEmpty)
        precondition(ConversationMetadataPass.batches(["gh_repeat", "gh_repeat"]).isEmpty)
        let verified: [ContactProfile] = [
            .init(id: "gh_official", displayName: "读报", businessKind: .official),
            .init(id: "gh_service", displayName: "服务入口", businessKind: .service),
        ]
        precondition(!store.rememberConversationContacts(verified, requested: ["gh_official"]))
        precondition(store.rememberConversationContacts([verified[0]], requested: ["gh_official", "gh_unresolved"]))
        precondition(store.pendingConversationMetadata() == ["gh_service", "gh_unresolved"])
        precondition(store.rememberConversationContacts([verified[1]], requested: ["gh_service"]))
        store.togglePin("test@chatroom")
        let all = store.conversationListing("", categories: [])
        precondition(all.chats.first?.id == "test@chatroom")
        precondition(all.totalUnread == 6 && all.unclassifiedCount == 1)
        precondition(all.unread[.direct] == 1 && all.unread[.group] == 1 &&
                     all.unread[.official] == 1 && all.unread[.service] == 1)
        let both = store.conversationListing("周末", categories: [.group, .service])
        precondition(both.chats.map(\.id) == ["test@chatroom", "gh_service"])
        precondition(both.totalUnread == all.totalUnread && both.unread == all.unread)
        precondition(store.conversationListing("读报", categories: [.official]).chats.map(\.id) == ["gh_official"])
        precondition(store.conversationListing("读报", categories: [.service]).chats.isEmpty)
        precondition(store.conversationListing("", categories: [.direct]).chats.map(\.id) == ["friend_one"])
        precondition(ConversationCategory.classify("room@im.chatroom", business: nil) == .group)
        let peer = "gh_unresolved"
        let named = ContactProfile(id: peer, displayName: "保存的备注", alias: "fixture_alias")
        precondition(store.rememberContact(named, requested: peer))
        let wireCard = ContactProfile(id: peer, displayName: peer, businessKind: .official)
        precondition(store.rememberConversationContacts([wireCard], requested: [peer]))
        precondition(store.needsConversationMetadata(peer))  // an earlier response must not clobber a new card
        precondition(store.rememberConversationContacts([wireCard], requested: [peer], baseline: [peer: named]))
        precondition(store.conversationListing("fixture_alias", categories: [.official]).chats.map(\.title) == ["保存的备注"])
        precondition(store.pendingConversationMetadata().isEmpty)
        print("Conversation metadata batching, partial results, stale names and classification passed.")
    }
}
