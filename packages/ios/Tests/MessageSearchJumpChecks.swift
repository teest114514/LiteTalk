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
        let searchRequest = InboxSearchRequest("  cafe  ", scope: .messages, categories: [], messageLimit: 2)!
        let readRevision = store.inboxSearchRevision
        let beforeSearch = disk.data
        let offMain = await store.searchInboxInBackground(searchRequest, revision: readRevision, permitted: { true })
        precondition(offMain?.messages.map(\.id) == all.messageHits.map(\.id))
        precondition(offMain?.messages.map(\.snippet) == all.messageHits.map(\.snippet))
        precondition(offMain?.messageCount == all.messageMatchCount && disk.data == beforeSearch)
        var admissionCount = 0
        let revoked = await store.searchInboxInBackground(searchRequest, revision: readRevision) {
            admissionCount += 1
            return admissionCount == 1
        }
        precondition(revoked == nil && admissionCount == 2)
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
        let stale = await store.searchInboxInBackground(searchRequest, revision: readRevision, permitted: { true })
        precondition(stale == nil)
        let currentRevision = store.inboxSearchRevision
        let afterRecall = await store.searchInboxInBackground(searchRequest, revision: currentRevision, permitted: { true })
        precondition(afterRecall?.messages.map(\.id) == [newer.key])
        var changedDuringSearch = false
        let snapshotChanged = await store.searchInboxInBackground(searchRequest, revision: currentRevision) {
            if changedDuringSearch {
                store.markRead(group)
            }
            changedDuringSearch = true
            return true
        }
        precondition(snapshotChanged == nil)
        precondition(store.searchAnchor(newer.key, in: group, history: store.history(group)) == newer.key)
        if CommandLine.arguments.contains("--background-search-only") {
            print("Background inbox search checks passed: unchanged results, scope recheck, recalls and stale result rejection.")
            return
        }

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
        precondition(!inventory.due(at: now + .seconds(60)) && inventory.due(at: now + .seconds(24 * 3600)))
        let cold = ForegroundDirectorySchedule()
        let wall = Date()
        var cached = DirectoryCache()
        cached.lastFullSync = wall
        precondition(!cold.due(at: now, cache: cached, date: wall))
        precondition(cold.due(at: now, cache: cached, date: wall.addingTimeInterval(86400)))
        cached.more = true
        precondition(cold.due(at: now, cache: cached, date: wall))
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

        let moment = ContinuousClock.now
        var decodedCache = ContactAvatarCache<String>(limit: 4, byteLimit: 8)
        let firstThumb = ContactAvatarKey(peer: "first", room: nil)
        let secondThumb = ContactAvatarKey(peer: "second", room: nil)
        let thirdThumb = ContactAvatarKey(peer: "third", room: nil)
        decodedCache.put("first", for: firstThumb, at: moment, cost: 4)
        decodedCache.put("second", for: secondThumb, at: moment, cost: 4)
        precondition(decodedCache.get(firstThumb, at: moment)?.value == "first")
        decodedCache.put("third", for: thirdThumb, at: moment, cost: 4)
        precondition(decodedCache.get(secondThumb, at: moment) == nil)
        precondition(decodedCache.get(firstThumb, at: moment)?.value == "first")
        precondition(decodedCache.get(thirdThumb, at: moment)?.value == "third")
        decodedCache.put("oversized", for: secondThumb, at: moment, cost: 9)
        precondition(decodedCache.get(secondThumb, at: moment) == nil)
        precondition(ContactAvatarMemoryPolicy.cost(width: 256, height: 128, bytesPerRow: 1024) == 131072)
        precondition(ContactAvatarMemoryPolicy.cost(width: 257, height: 128, bytesPerRow: 1024) == nil)
        precondition(ContactAvatarMemoryPolicy.cost(width: 2, height: 128, bytesPerRow: Int.max) == nil)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let avatars = ContactAvatarDiskCache(directory: ContactAvatarDiskCache.accountDirectory("fixture_owner", beneath: temp), limit: 1)
        let foreign = ContactAvatarDiskCache(directory: ContactAvatarDiskCache.accountDirectory("other_owner", beneath: temp))
        let avatar = ContactAvatarKey(peer: peer, room: nil)
        let thumb = Data([1, 2, 3])
        try avatars.write(thumb, for: avatar)
        precondition(avatars.read(avatar)?.pixels == thumb)
        precondition(foreign.read(avatar) == nil)
        precondition(avatars.read(avatar, now: .now.addingTimeInterval(3500))?.refreshAfter ?? 0 > 0)
        precondition(avatars.read(avatar, now: .now.addingTimeInterval(3700))?.refreshAfter == 0)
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
        let recent = ContactAvatarDiskCache(directory: temp.appendingPathComponent("recency"), limit: 2)
        let third = ContactAvatarKey(peer: "fixture_third", room: nil)
        let fourth = ContactAvatarKey(peer: "fixture_fourth", room: nil)
        try recent.write(Data([1]), for: avatar)
        try recent.write(Data([2]), for: second)
        let candidates = try FileManager.default.contentsOfDirectory(at: recent.directory, includingPropertiesForKeys: nil)
        let olderThumb = try candidates.first { try Data(contentsOf: $0) == Data([1]) }!
        let newerThumb = try candidates.first { try Data(contentsOf: $0) == Data([2]) }!
        func modified(_ url: URL) throws -> Date {
            try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        }
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-7200)], ofItemAtPath: olderThumb.path)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-4000)], ofItemAtPath: newerThumb.path)
        let beforeAccess = try modified(olderThumb)
        precondition(recent.read(avatar)?.refreshAfter == 0)
        recent.recordUse(avatar)
        let marker = olderThumb.deletingPathExtension().appendingPathExtension("used")
        precondition(FileManager.default.fileExists(atPath: marker.path))
        let afterAccess = try modified(olderThumb)
        precondition(beforeAccess == afterAccess && recent.read(avatar)?.refreshAfter == 0)
        let reopenedAvatarCache = ContactAvatarDiskCache(directory: recent.directory, limit: 2)
        try reopenedAvatarCache.write(Data([3]), for: third)
        precondition(reopenedAvatarCache.read(avatar)?.pixels == Data([1]))
        precondition(reopenedAvatarCache.read(second) == nil)

        let sentinel = temp.appendingPathComponent("not-an-avatar")
        try Data([33]).write(to: sentinel)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-3600)], ofItemAtPath: sentinel.path)
        let sentinelDate = try modified(sentinel)
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: sentinel)
        reopenedAvatarCache.recordUse(avatar)
        let sentinelUnchanged = try modified(sentinel) == sentinelDate && Data(contentsOf: sentinel) == Data([33])
        precondition(sentinelUnchanged)
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(-ContactAvatarDiskCache.maximumAge - 60)],
            ofItemAtPath: olderThumb.path)
        precondition(reopenedAvatarCache.read(avatar) == nil)
        try reopenedAvatarCache.write(Data([4]), for: fourth)
        precondition(!FileManager.default.fileExists(atPath: marker.path))
        precondition(FileManager.default.fileExists(atPath: sentinel.path))
        print("Directory paging, name priority, avatar refresh/cache isolation, and peer search passed.")
    }
}
