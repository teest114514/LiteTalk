import Foundation

private final class DirectoryDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum DirectoryChecks {
    static func main() async throws {
        let samples = ["#群", "张三", "Élodie", "Alice", "2名", "李四", "かな", "🥝"]
        let ordered = samples.sortedByDirectoryKey { .init(label: $0, id: $0) }
        precondition(Array(ordered.prefix(4)) == ["Alice", "Élodie", "李四", "张三"])
        precondition(DirectorySortKey(label: "重", id: "z", pronunciation: "chong") < DirectorySortKey(label: "D", id: "d"))
        precondition(DirectorySortKey(label: "Li", id: "a") < DirectorySortKey(label: "li", id: "b"))
        if CommandLine.arguments.contains("--categories-only") {
            await checkDirectoryCategories()
            return
        }
        if CommandLine.arguments.contains("--announcements-only") {
            await checkGroupAnnouncementRefresh()
            return
        }
        if CommandLine.arguments.contains("--roster-refresh-only") {
            await checkRosterRefresh()
            return
        }
        if CommandLine.arguments.contains("--roster-only") {
            try await checkRosterEvidence()
            return
        }
        let disk = DirectoryDisk()
        let store = DemoStore(liveAccount: "owned_test", disk: disk)
        precondition(store.directoryMatches().isEmpty)
        await store.refreshDirectory(authorized: { true }) { cursor in
            return .init(contacts: cursor.contacts + 1, rooms: cursor.rooms + 2, more: true,
                         identities: ["id-" + String(cursor.contacts), "owned_test"])
        }
        precondition(store.directoryStatus == .partial && store.directoryMatches().count == 4)
        let reopened = DemoStore(liveAccount: "owned_test", disk: disk)
        precondition(reopened.directoryStatus == .partial)
        await reopened.refreshDirectory(authorized: { true }) { cursor in
            precondition(cursor == .init(contacts: 4, rooms: 8))
            return .init(contacts: 5, rooms: 9, more: false, identities: ["room@chatroom", "alice"])
        }
        precondition(reopened.directoryStatus == .updated && reopened.directoryMatches().count == 6)
        precondition(reopened.chats.isEmpty, "directory-only data should not populate inbox")
        precondition(reopened.rememberContact(.init(id: "alice", displayName: "Alice 👩‍💻"), requested: "alice"))
        precondition(reopened.directoryMatches("Alice").map(\.id) == ["alice"])
        let profile = ContactProfile(id: "id-0", displayName: "区", nickname: "重", remark: "区", nicknamePinyin: "chong", remarkPinyin: "ou")
        precondition(reopened.rememberContact(profile, requested: profile.id))
        let nickname = GroupMember(id: profile.id, displayName: "重", displaysNickname: true)
        let roomName = GroupMember(id: profile.id, displayName: "重")
        precondition(reopened.memberSortKey(nickname) == DirectorySortKey(label: "区", id: profile.id, pronunciation: "ou"))
        precondition(reopened.memberSortKey(nickname, includePrivate: false) == DirectorySortKey(label: "重", id: profile.id, pronunciation: "chong"))
        precondition(reopened.memberSortKey(roomName, includePrivate: false) == DirectorySortKey(label: "重", id: profile.id))
        let savedContact = reopened.directoryMatches("区").first { $0.id == profile.id }!
        precondition(reopened.directorySortKey(savedContact) == DirectorySortKey(label: "区", id: profile.id, pronunciation: "ou"))

        precondition(!reopened.rememberContact(.init(id: "id-0", displayName: "Foreign"), requested: "alice"))
        precondition(reopened.enqueueText("hi", to: "alice") != nil)
        precondition(reopened.enqueueText("hi", to: "unknown") == nil)

        let role = GroupMember(id: "alice", displayName: "Alice", role: .owner)
        let partial = GroupRoster(room: "room@chatroom", version: 12, complete: false, members: [role])
        precondition(reopened.rememberRoster(partial, requested: partial.room))
        precondition(reopened.roster(for: partial.room)?.complete == false)
        let stale = GroupRoster(room: partial.room, version: 11, complete: true, members: [role])
        precondition(!reopened.rememberRoster(stale, requested: partial.room))
        let duplicate = GroupRoster(room: partial.room, version: 13, complete: true, members: [role, role])
        precondition(!reopened.rememberRoster(duplicate, requested: partial.room))
        precondition(reopened.roster(for: partial.room) == partial)
        let committed = disk.bytes
        await reopened.refreshDirectory(authorized: { true }) { cursor in
            if cursor.contacts == 0 {
                return .init(contacts: 1, rooms: 0, more: true, identities: ["new-uncommitted"])
            }
            return .init(contacts: 1, rooms: 0, more: true, identities: [])
        }
        precondition(reopened.directoryStatus == .failed && disk.bytes == committed)
        precondition(!reopened.isKnownIdentity("new-uncommitted"))
        var authorized = true
        await reopened.refreshDirectory(authorized: { authorized }) { _ in
            authorized = false
            return .init(contacts: 2, rooms: 0, more: false, identities: ["late"])
        }
        precondition(!reopened.isKnownIdentity("late") && disk.bytes == committed)
        let other = DemoStore(liveAccount: "foreign", disk: disk)
        precondition(other.directoryMatches().isEmpty && other.status == .failed)
        print("Directory checks passed: paging resume, scoped labels, separate inbox, partial roster, stale or malformed results, and revocation.")
    }

    private static func checkDirectoryCategories() async {
        let account = "owned_test", person = "alice", group = "book@chatroom", enterpriseGroup = "tools@qy_g"
        let service = "gh_service_fixture", official = "gh_official_fixture", unknown = "gh_unknown_fixture"
        let disk = DirectoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: [
                account, person, group, enterpriseGroup, service, official, unknown,
                "filehelper", "brandservicesessionholder", "weixin"
            ])
        }
        precondition(store.rememberContact(.init(id: person, displayName: "同事小林", nickname: "阿林",
                                                 alias: "alice_alias", remark: "同事小林"), requested: person))
        precondition(store.rememberContact(.init(id: service, displayName: "已保存名称"), requested: service))
        precondition(store.rememberContact(.init(id: official, displayName: "订阅示例", businessKind: .official,
                                                 alias: "official_alias"), requested: official))
        precondition(store.categorizedDirectory()[.service] == nil)
        precondition(Set(store.pendingDirectoryBusinessTypes()) == [service, unknown])
        precondition(store.pendingDirectoryNames(excluding: [], prioritizing: [service]) == [service])
        precondition(store.rememberDirectoryNames([.init(id: service, displayName: service, businessKind: .service)],
                                                  requested: [service]))
        let buckets = store.categorizedDirectory()
        precondition(buckets[.direct]?.map(\.id) == [person])
        precondition(Set((buckets[.group] ?? []).map(\.id)) == [group, enterpriseGroup])
        precondition(buckets[.group]?.allSatisfy(\.group) == true)
        precondition(buckets[.service]?.map(\.title) == ["已保存名称"])
        precondition(buckets[.official]?.map(\.id) == [official])
        precondition(store.categorizedDirectory("同事小林 alice_alias")[.direct]?.map(\.id) == [person])
        precondition(store.categorizedDirectory("official_alias")[.official]?.map(\.id) == [official])
        precondition(store.categorizedDirectory(unknown).isEmpty)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.categorizedDirectory()[.service]?.map(\.title) == ["已保存名称"])
        precondition(reopened.chats.isEmpty, "address-book buckets do not create chat rows")
        print("Directory category checks passed: verified types, no system peers, scoped search, and preserved names.")
    }

    private static func checkGroupAnnouncementRefresh() async {
        let account = "owned_test", room = "known@chatroom", other = "other@chatroom"
        let disk = DirectoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 0, rooms: 1, more: false, identities: [room, other])
        }
        let roster = GroupRoster(room: room, version: 7, complete: true, members: [
            .init(id: account, displayName: "Owner", role: .owner)
        ])
        func detail(_ version: UInt32, _ text: String, room: String? = nil) -> GroupAnnouncement {
            .init(room: room ?? roster.room, version: version, text: text, publishedAt: 1_800_000_000)
        }
        func review(_ detail: GroupAnnouncement) -> GroupManagementSnapshot {
            .init(room: room, version: String(repeating: "a", count: 64), title: nil, roster: roster,
                  canRemove: true, announcement: detail.text, announcementDetail: detail)
        }
        let before = detail(2, "Original notice")
        precondition(store.rememberGroupManagement(review(before), requested: room))
        precondition(store.groupAnnouncement(room) == before && store.canClearGroupAnnouncement(from: review(before)))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [], deferred: [],
                  rosterVersions: [room: 6], announcementVersions: [room: 5, other: 6])
        }
        precondition(store.groupAnnouncement(room) == nil && store.groupAnnouncementNeedsRefresh(room))
        precondition(!store.groupAnnouncementNeedsRefresh(other) && store.roster(for: room)?.complete == true)
        precondition(!store.canClearGroupAnnouncement(from: review(before)))
        precondition(DemoStore(liveAccount: account, disk: disk).groupAnnouncement(room) == nil)
        let old = detail(4, "Delayed reply")
        precondition(!store.rememberGroupAnnouncement(old, requested: room))
        precondition(store.rememberGroupManagement(review(old), requested: room))
        precondition(store.groupAnnouncement(room) == nil)
        precondition(!store.rememberGroupAnnouncement(detail(5, "Foreign", room: other), requested: room))
        let new = detail(5, "Current announcement")
        precondition(store.rememberGroupAnnouncement(new, requested: room))
        precondition(store.groupAnnouncement(room) == new && !store.groupAnnouncementNeedsRefresh(room))
        precondition(!store.canClearGroupAnnouncement(from: review(before)) &&
                     store.canClearGroupAnnouncement(from: review(new)))
        precondition(!store.rememberGroupAnnouncement(old, requested: room))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], announcementVersions: [room: 5])
        }
        precondition(store.groupAnnouncement(room) == new)
        print("Group announcement checks passed: exact room and version, independent roster, cache hiding and clear reauthorization.")
    }

    private static func checkRosterRefresh() async {
        let account = "owned_test", room = "known@chatroom", other = "other@chatroom"
        let disk = DirectoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 0, rooms: 1, more: false, identities: [room, other])
        }
        let members: [GroupMember] = [
            .init(id: account, displayName: "Owner", role: .owner),
            .init(id: "old_peer", displayName: "Known Member", role: .admin),
        ]
        func roster(_ version: UInt32, complete: Bool = true, rows: [GroupMember]? = nil) -> GroupRoster {
            .init(room: room, version: version, complete: complete, members: rows ?? members)
        }
        precondition(store.rememberRoster(roster(2), requested: room))
        precondition(store.canOfferMentionEveryone(in: room) && store.permitsMentions(["old_peer"], in: room))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [], deferred: [], rosterVersions: [room: 4, other: 6])
        }
        precondition(store.snapshot.cursor == [1] && store.snapshot.directory?.rosterRefreshVersions == [room: 4])
        precondition(store.roster(for: room)?.members.map(\.displayName) == members.map(\.displayName))
        precondition(store.roster(for: room)?.complete == false && store.roster(for: room)?.members.allSatisfy { $0.role == nil } == true)
        precondition(!store.canOfferMentionEveryone(in: room) && !store.permitsMentions(["old_peer"], in: room))
        precondition(!store.rememberRoster(roster(3), requested: room))
        precondition(!store.rememberRoster(roster(5, complete: false), requested: room))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.roster(for: room)?.complete == false)

        let first = ContinuousClock.now
        var schedule = ForegroundRosterSchedule()
        precondition(schedule.take([room: 4, other: 6], at: first) == room)
        precondition(schedule.take([room: 4, other: 6], at: first.advanced(by: .seconds(1))) == nil)
        precondition(schedule.take([room: 4, other: 6], at: first.advanced(by: .seconds(3))) == other)
        precondition(schedule.take([room: 4, other: 6], at: first.advanced(by: .seconds(8))) == nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], rosterVersions: [room: 5])
        }
        precondition(schedule.take([room: 5, other: 6], at: first.advanced(by: .seconds(9))) == room)
        precondition(!store.rememberRoster(roster(4), requested: room))
        let newer: [GroupMember] = [members[0], .init(id: "new_peer", displayName: "New Member")]
        precondition(store.rememberRoster(roster(5, rows: newer), requested: room))
        precondition(store.snapshot.directory?.rosterRefreshVersions?.isEmpty == true)
        precondition(store.canOfferMentionEveryone(in: room) && store.permitsMentions(["new_peer"], in: room))
        precondition(!store.permitsMentions(["old_peer"], in: room))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], rosterVersions: [room: 4])
        }
        precondition(store.roster(for: room)?.complete == true && store.snapshot.directory?.rosterRefreshVersions?.isEmpty == true)
        print("Roster refresh checks passed: durable version fence, stale and partial rejection, one scheduled attempt and exact complete restoration.")
    }

    private static func checkRosterEvidence() async throws {
        let account = "owned_test", room = "room@chatroom", disk = DirectoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 0, rooms: 1, more: false, identities: [room])
        }
        let prior: [GroupMember] = [
            .init(id: account, displayName: "Old own", role: .owner),
            .init(id: "alice", displayName: "Old room alias", nickname: "Alice"),
            .init(id: "bob", displayName: "Preserved display", role: .admin, nickname: "Robert"),
            .init(id: "departed", displayName: "Old Member"),
        ]
        precondition(store.rememberRoster(.init(room: room, version: 1, complete: true, members: prior), requested: room))
        precondition(store.canOfferMentionEveryone(in: room))
        let raw = Data("""
            {"room":"room@chatroom","version":2,"complete":true,"members":[
              {"id":"owned_test","displayName":"owned_test","role":"owner","nameNotReported":true},
              {"id":"alice","displayName":"Alice"},
              {"id":"bob","displayName":"bob","nameNotReported":true},
              {"id":"new","displayName":"new","nameNotReported":true}
            ]}
            """.utf8)
        let reply = try JSONDecoder().decode(GroupRoster.self, from: raw)
        precondition(store.rememberRoster(reply, requested: room))
        let cached = store.roster(for: room)!
        let names = Dictionary(uniqueKeysWithValues: cached.members.map { ($0.id, $0.displayName) })
        precondition(names == [account: "Old own", "alice": "Alice", "bob": "Preserved display", "new": "new"])
        precondition(cached.members.first { $0.id == "bob" }?.nickname == "Robert")
        precondition(cached.members.first { $0.id == "bob" }?.role == nil)
        precondition(cached.members.allSatisfy { $0.nameNotReported == nil })

        let partial = GroupRoster(room: room, version: 3, complete: false,
                                 members: [.init(id: "alice", displayName: "New room name")])
        precondition(store.rememberRoster(partial, requested: room))
        let merged = store.roster(for: room)!
        precondition(!merged.complete && merged.members.count == 4 && !store.canOfferMentionEveryone(in: room))
        precondition(merged.members.first { $0.id == account }?.role == nil)
        precondition(merged.members.first { $0.id == "alice" }?.displayName == "New room name")
        precondition(!store.rememberRoster(reply, requested: room), "stale full evidence cannot restore roles")
        let malformed = GroupRoster(room: room, version: 4, complete: true, members: [
            .init(id: "alice", displayName: "Unreported but injected", nameNotReported: true)
        ])
        let current = disk.bytes
        precondition(!store.rememberRoster(malformed, requested: room) && current == disk.bytes)

        let managementRoster = GroupRoster(room: room, version: 4, complete: true, members: [
            .init(id: account, displayName: account, role: .owner), // reported fields cleared, no cache reuse
            .init(id: "alice", displayName: "alice", nameNotReported: true)
        ])
        let read = GroupManagementSnapshot(room: room, version: String(repeating: "a", count: 64),
                                           title: nil, roster: managementRoster, canRemove: true, myName: "")
        precondition(read.matches(.init(.myName, room: room, name: "")))
        precondition(store.rememberGroupManagement(read, requested: room))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let after = reopened.roster(for: room)!
        precondition(after.members.map(\.displayName) == [account, "New room name"])
        precondition(after.members.allSatisfy { $0.nameNotReported == nil } && reopened.canOfferMentionEveryone(in: room))
        print("Roster evidence checks passed: cleared vs unreported, exact full membership, partial role fencing, and persistence.")
    }
}
