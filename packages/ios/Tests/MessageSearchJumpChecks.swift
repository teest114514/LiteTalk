import Foundation

private final class SearchDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor
@main
private enum MessageSearchJumpChecks {
    static func main() async throws {
        let disk = SearchDisk()
        let store = DemoStore(liveAccount: "fixture_owner", disk: disk)
        let peer = "fixture_peer", group = "fixture_group@chatroom"
        let café = "Café"
        let older = ChatMessage(id: "1101", threadID: peer,
                                body: String(repeating: "x", count: 64) + "\n" + café + " 🍩 周末",
                                outgoing: false, timestamp: 100)
        let newer = ChatMessage(id: older.id, threadID: group, body: "会议 Café",
                                outgoing: false, timestamp: 200)
        var note = ChatMessage(id: "1103", threadID: peer, body: "合并转发",
                               outgoing: false, timestamp: 130)
        note.attachedForward = .init(title: "前台笔记", summary: nil, transcript: "记录：周三有培训",
                                    truncated: false, locatorHash: nil, protectedPacket: nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [older, newer, note], deferred: [])
        }
        let first = store.conversationListing("  cafe  ", categories: [], messageLimit: 1)
        precondition(first.messageMatchCount == 2 && first.messageHits.map(\.id) == [newer.key])
        let all = store.conversationListing("cafe", categories: [], messageLimit: 2)
        precondition(all.messageHits.map(\.id) == [newer.key, older.key])
        precondition(Set(all.messageHits.map(\.id)).count == 2)
        let snippet = all.messageHits[1].snippet
        precondition(snippet.before.hasPrefix("…") && !snippet.before.contains("\n"))
        precondition(snippet.match == café && snippet.after.contains("🍩"))
        precondition(store.conversationListing("cafe", categories: [.group], messageLimit: 20)
            .messageHits.map(\.id) == [newer.key])
        precondition(store.conversationListing("培训", categories: [.direct], messageLimit: 20)
            .messageHits.first?.id == note.key)
        precondition(store.conversationListing(" ", categories: [], messageLimit: 20).messageHits.isEmpty)
        precondition(store.searchAnchor(older.key, in: peer, history: store.history(peer)) == older.key)
        precondition(store.searchAnchor(older.key, in: group, history: store.history(group)) == nil)
        let missing = MessageKey(threadID: peer, serverOrLocalID: "1150")
        precondition(store.searchAnchor(missing, in: peer, history: store.history(peer)) == nil)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [older.serviceKey])
        }
        precondition(store.searchAnchor(older.key, in: peer, history: store.history(peer)) == nil)
        precondition(store.conversationListing("cafe", categories: [], messageLimit: 20)
            .messageHits.map(\.id) == [newer.key])
        precondition(store.searchAnchor(newer.key, in: group, history: store.history(group)) == newer.key)

        let saved = "fixture_saved", directoryOnly = "fixture_contact"
        let directoryGroup = "directory_only@chatroom", removed = "cafe_removed"
        let historical = "cafe_history", openim = "zz_fixture@openim"
        // Both the ID-only cache and the absence of an inventory page must
        // still allow an already synced conversation to resolve its name.
        precondition(store.rememberContact(.init(id: peer, displayName: peer), requested: peer))
        precondition(store.pendingDirectoryNames(excluding: [], prioritizing: ["foreign", peer]) == [peer])
        precondition(store.rememberDirectoryNames([.init(id: peer, displayName: "会话昵称", nickname: "会话昵称")],
                                                  requested: [peer]))
        precondition(store.chats.first { $0.id == peer }?.title == "会话昵称")
        precondition(!store.rememberDirectoryNames([.init(id: "foreign", displayName: "伪造")], requested: ["foreign"]))
        await store.refreshDirectory(pageLimit: 1, authorized: { true }) { cursor in
            precondition(cursor == .init())
            return .init(contacts: 1, rooms: 1, more: true, identities: [saved, directoryOnly])
        }
        precondition(store.directoryStatus == .partial)
        await store.refreshDirectory(pageLimit: 1, authorized: { true }) { cursor in
            precondition(cursor == .init(contacts: 1, rooms: 1))
            return .init(contacts: 2, rooms: 1, more: false,
                         identities: [directoryGroup, removed, "filehelper", openim])
        }
        precondition(store.directoryStatus == .updated)
        var schedule = DirectoryNameSchedule()
        let now = ContinuousClock.now
        var inventory = ForegroundDirectorySchedule()
        precondition(inventory.due(at: now))
        inventory.completed(.partial, at: now)
        precondition(!inventory.due(at: now + .seconds(2)) && inventory.due(at: now + .seconds(3)))
        inventory.completed(.updated, at: now)
        precondition(!inventory.due(at: now + .seconds(60)) && inventory.due(at: now + .seconds(30 * 60)))
        precondition(schedule.due(at: now))
        precondition(store.pendingDirectoryNames(excluding: schedule.attempted) == [removed, directoryGroup])
        schedule.completed([removed, directoryGroup], received: [directoryGroup], at: now)
        precondition(schedule.singleOnly == [removed])
        precondition(store.pendingDirectoryNames(excluding: schedule.excluded(at: now),
                                                 singleOnly: schedule.singleOnly) == [removed])
        schedule.completed([removed], received: [], at: now)
        precondition(!schedule.due(at: now) && schedule.due(at: now + .seconds(1)))
        precondition(schedule.excluded(at: now + .seconds(29)).contains(removed) &&
                     !schedule.excluded(at: now + .seconds(30)).contains(removed))
        let batch = store.pendingDirectoryNames(excluding: [removed])
        precondition(batch == [directoryGroup, directoryOnly])
        precondition(!store.rememberDirectoryNames([.init(id: "foreign", displayName: "foreign")], requested: batch))
        precondition(!store.rememberDirectoryNames([.init(id: directoryOnly, displayName: "Valid", alias: "\u{202e}invalid")], requested: batch))
        precondition(store.rememberDirectoryNames([
            .init(id: directoryGroup, displayName: "Café 工作群", nickname: "周末安排"),
            .init(id: directoryOnly, displayName: "Café 茗", nickname: "最初昵称", alias: "fixture_alias", remark: "Café 茗"),
        ], requested: batch))
        precondition(store.rememberDirectoryNames([.init(id: saved, displayName: "Café 晴")], requested: [saved]))
        precondition(store.pendingDirectoryNames(excluding: [removed, group]) == [openim])
        precondition(store.rememberDirectoryNames([.init(id: directoryOnly, displayName: "迟到的备注")], requested: [directoryOnly]))
        precondition(store.directoryMatches("最初昵称").map(\.id) == [directoryOnly])
        precondition(store.directoryMatches("迟到的备注").isEmpty)
        precondition(store.isKnownIdentity(removed))
        func stub(_ id: String, thread: String) -> ChatMessage {
            .init(id: id, threadID: thread, body: "本机记录", outgoing: false, timestamp: 300)
        }
        func request(_ id: String, peer: String, text: String, time: UInt32, incoming: Bool = true) -> IncomingFriendEvent {
            .init(peer: peer, serverID: id, timestamp: time, greeting: text, incoming: incoming, eligible: false,
                  sourceHash: String(repeating: "a", count: 64), protectedPacket: nil)
        }
        let requestHistory = [
            request("2111", peer: "fixture_other@stranger", text: "Café 见过", time: 200),
            request("2112", peer: "fixture_other", text: "这是最新的申请", time: 300),
            request("2113", peer: "fixture_outgoing", text: "Café", time: 400, incoming: false),
        ]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [
                stub("2101", thread: saved), stub("2102", thread: historical), stub("2103", thread: removed)
            ], deferred: [], friendRequests: requestHistory, contactRemovals: [removed])
        }
        func search(_ value: String, _ scope: InboxSearchScope, _ categories: Set<ConversationCategory> = []) -> InboxSearchResults {
            store.inboxSearch(value, scope: scope, messageCategories: categories, messageLimit: 1)
        }
        let combined = search("  cafe  ", .all)
        precondition(Set(combined.contacts.map(\.id)) == [saved, directoryOnly] && combined.contacts.count == 2)
        precondition(combined.groups.map(\.id) == [directoryGroup])
        precondition(combined.others.map(\.id) == [historical])
        precondition(combined.requests.map(\.peer) == ["fixture_other"])
        precondition(combined.requests.first?.greeting == "Café 见过")
        precondition(combined.messageCount == 1 && combined.messages.map(\.id) == [newer.key])
        precondition(search("fixture_alias", .all).contacts.map(\.title) == ["Café 茗"])
        let crossField = "  CAFÉ\t最初昵称\u{3000}FIXTURE_ALIAS\ncontact  "
        let contact = store.directoryMatches(crossField)
        precondition(contact.map(\.id) == [directoryOnly])
        precondition(store.pickerSecondaryNames(for: contact[0]) == ["最初昵称", "fixture_alias"])
        precondition(store.directoryMatches(crossField + "缺少").isEmpty)
        precondition(store.directoryMatches(String(repeating: "字", count: 200)).isEmpty)
        precondition(search(crossField, .contacts).contacts.map(\.id) == [directoryOnly])
        precondition(search("周末安排 工作群", .groups).groups.map(\.id) == [directoryGroup])
        precondition(search("Café 会议", .messages).isEmpty, "message search is still phrase-based")
        precondition(store.pickableConversations("安排 工作群", scope: .groups, excluding: []).map(\.id) == [directoryGroup])
        precondition(store.pickableConversations("安排 工作群", scope: .nonGroup, excluding: []).isEmpty)
        precondition(store.pickableConversations(crossField, scope: .nonGroup, excluding: []).map(\.id) == [directoryOnly])
        precondition(store.pickableConversations(crossField, scope: .all, excluding: [directoryOnly]).isEmpty)
        precondition(store.pickableConversations(removed, scope: .all, excluding: []).isEmpty)
        precondition(store.newDirectChatCandidates(crossField).map(\.id) == [directoryOnly])
        precondition(store.newDirectChat(directoryOnly)?.id == directoryOnly, "directory-only contact opens without prior history")
        for invalid in [directoryGroup, removed, historical, "filehelper", "not_in_directory", "FIXTURE_CONTACT"] {
            precondition(store.newDirectChat(invalid) == nil)
        }
        precondition(!store.rememberDirectoryNames([.init(id: removed, displayName: "迟到的备注")], requested: [removed]))
        precondition(!search("cafe", .contacts, [.group]).contacts.isEmpty)
        precondition(search("cafe", .messages, [.direct]).isEmpty)
        let others = search("cafe", .others)
        precondition(others.contacts.isEmpty && others.groups.isEmpty && others.messages.isEmpty && !others.others.isEmpty)
        precondition(search("cafe", .groups).others.isEmpty)
        precondition(search("cafe_removed", .all).isEmpty)
        precondition(search("  ", .all).isEmpty && search(String(repeating: "字", count: 200), .all).isEmpty)
        let otherAccount = DemoStore(liveAccount: "fixture_different", disk: disk)
        await otherAccount.refreshLive(authorized: { true }) { _ in
            preconditionFailure("Do not fetch over another account's sealed inbox")
        }
        precondition(otherAccount.inboxSearch("cafe", scope: .all, messageCategories: [], messageLimit: 20).isEmpty)
        precondition(otherAccount.pendingDirectoryNames(excluding: []).isEmpty)
        precondition(otherAccount.pickableConversations("Café", scope: .all, excluding: []).isEmpty)
        precondition(otherAccount.newDirectChatCandidates("").isEmpty && otherAccount.newDirectChat(directoryOnly) == nil)
        precondition(ContactProfile(id: peer, displayName: "same", nickname: "Nick", alias: "same", remark: "same").preferredName == "same")
        precondition(ContactProfile(id: peer, displayName: peer, nickname: "Nick", alias: "Alias").preferredName == "Nick")
        precondition(ContactProfile(id: peer, displayName: "Alias", alias: "Alias").preferredName == peer)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let avatars = ContactAvatarDiskCache(directory: ContactAvatarDiskCache.accountDirectory("fixture_owner", beneath: temp), limit: 1)
        let foreign = ContactAvatarDiskCache(directory: ContactAvatarDiskCache.accountDirectory("other_owner", beneath: temp))
        let avatar = ContactAvatarKey(peer: peer, room: nil)
        let thumb = Data([1, 2, 3])
        try avatars.write(thumb, for: avatar)
        precondition(avatars.read(avatar)?.pixels == thumb)
        precondition(foreign.read(avatar) == nil)
        precondition(avatars.read(avatar, now: .now.addingTimeInterval(25 * 3600))?.refreshAfter == 0)
        precondition(avatars.read(avatar, now: .now.addingTimeInterval(8 * 24 * 3600)) == nil)
        let scoped = ContactAvatarKey(peer: peer, room: group)
        try avatars.write(thumb, for: scoped)
        precondition(avatars.read(scoped) == nil)
        let old = try FileManager.default.contentsOfDirectory(at: avatars.directory, includingPropertiesForKeys: []).first!
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-60)], ofItemAtPath: old.path)
        let second = ContactAvatarKey(peer: saved, room: nil)
        try avatars.write(thumb, for: second)
        precondition(avatars.read(avatar) == nil && avatars.read(second)?.pixels == thumb)
        avatars.invalidate(second)
        precondition(avatars.read(second) == nil)
        print("Directory paging, name priority, avatar refresh/cache isolation, and peer search passed.")
    }
}
