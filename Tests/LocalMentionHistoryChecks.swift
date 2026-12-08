import Foundation

private final class MentionHistoryDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct MentionHistoryGroupDriver: GroupEditDriver {
    let account: String
    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult {
        .init(.needsReview, operation: attempt.operation)
    }
}

@MainActor
@main
private enum LocalMentionHistoryChecks {
    static func main() async {
        if CommandLine.arguments.contains("--backfill-only") {
            await backfillFromRetainedPackets()
            return
        }
        if CommandLine.arguments.contains("--rich-only") {
            await richReplays()
            return
        }
        let account = "mention_owner"
        let room = "reading_group@chatroom"
        let external = "partner@im.chatroom"
        let disk = MentionHistoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let direct = row("900", room, 300, "alice:\nField report", ids: [account], sender: "alice")
        let everyone = row("900", external, 400, "General announcement", ids: ["notify@all"])
        let both = row("901", room, 200, "Both targets", ids: [account, "notify@all"])
        let notForMe = row("902", room, 500, "For someone else", ids: ["alice"])
        let plain = row("903", room, 600, "@mention_owner was typed by hand")
        let outgoing = row("904", room, 700, "Outgoing mention", ids: [account], outgoing: true)
        let wrongThread = row("905", "direct_peer", 800, "not a group", ids: ["notify@all"])
        let invalidKey = row("placeholder", room, 900, "not anchorable", ids: [account])
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [direct, everyone, both, notForMe, plain,
                                                       outgoing, wrongThread, invalidKey], deferred: [])
        }
        precondition(store.rememberContact(.init(id: room, displayName: "Reading Room"), requested: room))
        precondition(store.rememberRoster(.init(room: room, version: 1, complete: true, members: [
            .init(id: account, displayName: "Self"), .init(id: "alice", displayName: "Alice Fixture")
        ]), requested: room))
        let beforeBrowsing = disk.bytes
        let first = store.localMentionHistory(limit: 1)
        precondition(first.count == 3 && first.items.first?.id == everyone.key)
        let initialIndex = store.localMentionCandidates()!
        let all = store.localMentionHistory()
        precondition(all.items.map(\.id) == [everyone.key, direct.key, both.key])
        precondition(all.items.map(\.kind) == [.everyone, .direct, .direct])
        precondition(all.items.allSatisfy(\.unread) && all.items.allSatisfy(store.permitsLocalMention))
        precondition(store.localMentionHistory(kind: .direct).items.map(\.id) == [direct.key, both.key])
        precondition(store.localMentionHistory(kind: .everyone).items.map(\.id) == [everyone.key])
        precondition(store.localMentionHistory(query: "reading room").count == 2)
        precondition(store.localMentionHistory(query: "alice fixture").items.first?.id == direct.key)
        let hit = all.items[1]
        precondition(hit.sender == "Alice Fixture" && hit.preview == "Field report")
        precondition(store.localMentionHistory(query: "field report", kind: .everyone).count == 0)
        precondition(store.localMentionHistory(query: String(repeating: "词", count: 150)).count == 0)
        precondition(store.localMentionHistory(scopedTo: [external]).items.map(\.id) == [everyone.key])
        precondition(store.localMentionHistory(scopedTo: []).count == 0)
        precondition(store.localMentionCandidates() === initialIndex)
        precondition(disk.bytes == beforeBrowsing)

        precondition(store.rememberContact(.init(id: room, displayName: "Updated Fixture Room"), requested: room))
        precondition(store.localMentionHistory(query: "updated fixture room").count == 2)
        precondition(store.localMentionCandidates() === initialIndex, "directory edits must not rebuild row offsets")

        let separate = DemoStore(liveAccount: "other_account", disk: MentionHistoryDisk())
        await separate.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [everyone], deferred: [])
        }
        precondition(separate.localMentionHistory().count == 1 && !separate.permitsLocalMention(all.items[0]))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [direct.key])
        }
        precondition(store.localMentionHistory().items.map(\.id) == [everyone.key, both.key])
        precondition(!store.permitsLocalMention(hit))
        let afterRecallIndex = store.localMentionCandidates()!
        store.markRead(external)
        precondition(store.localMentionHistory(kind: .everyone).items.first?.unread == false)
        precondition(store.localMentionCandidates() === afterRecallIndex, "read state must not rebuild row offsets")
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.localMentionHistory().items.map(\.id) == [everyone.key, both.key])
        let roster = store.roster(for: room)!
        let view = GroupManagementSnapshot(room: room, version: String(repeating: "a", count: 64),
                                           title: "Updated Fixture Room", roster: roster, canRemove: false)
        let leave = await store.editGroup(.init(.leave, room: room), from: view,
                                          using: MentionHistoryGroupDriver(account: account))
        precondition(leave.status == .needsReview && store.isGroupDeparturePending(room))
        precondition(store.localMentionHistory().items.map(\.id) == [everyone.key])
        precondition(store.rememberGroupDeparture(requested: room))
        precondition(store.localMentionHistory().items.map(\.id) == [everyone.key])
        precondition(store.localMentionCandidates() === afterRecallIndex)
        print("Local mention history checks passed: exact metadata, index reuse, search, paging, account scope, recall and group departure.")
    }

    private static func richReplays() async {
        let account = "rich_fixture_owner"
        let room = "rich_group@chatroom"
        let disk = MentionHistoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        var location = row("491", room, 300, "位置")
        location.attachedLocation = .init(latitude: 10, longitude: 20, name: "Fixture park",
                                          address: nil, scale: nil, mapType: nil, poiId: nil, coordinateSystem: "unknown")
        var picture = row("492", room, 400, "图片")
        picture.attachedImage = .init(variants: [], protectedPacket: nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [location, picture], deferred: [])
        }
        let before = store.unreadCount
        precondition(before == 2 && store.localMentionHistory().count == 0)
        let emptyIndex = store.localMentionCandidates()!
        location.mentionIDs = [account]
        picture.mentionIDs = ["notify@all"]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [location, picture], deferred: [])
        }
        precondition(store.snapshot.cursor == [2] && store.unreadCount == before)
        let originals = store.localMentionHistory().items
        precondition(store.localMentionCandidates() !== emptyIndex, "same-count row mutations invalidate the index")
        precondition(originals.map(\.id) == [picture.key, location.key] && originals.map(\.kind) == [.everyone, .direct])
        precondition(store.localMentionHistory(query: "fixture park").items.first?.id == location.key)
        precondition(DemoStore(liveAccount: account, disk: disk).localMentionHistory().count == 2)
        let previous = disk.bytes
        var conflict = location
        conflict.mentionIDs = ["other"]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [conflict], deferred: [])
        }
        precondition(disk.bytes == previous && store.snapshot.cursor == [2])
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [location.key])
        }
        precondition(!store.permitsLocalMention(originals[1]) && store.localMentionHistory().count == 1)
        print("Rich mention checks passed: compatible replay, conflict rejection, durable metadata and recall.")
    }

    private static func backfillFromRetainedPackets() async {
        let account = "backfill_owner", room = "fixture@chatroom", other = "other@im.chatroom"
        let disk = MentionHistoryDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let direct = "<msgsource><atuserlist>\(account)</atuserlist></msgsource>"
        let all = "<msgsource><atuserlist>notify@all</atuserlist></msgsource>"
        let nested = "<msgsource><quote><atuserlist>\(account)</atuserlist></quote></msgsource>"
        func image(_ id: UInt64, thread: String? = nil, samePacketThread: String? = nil,
                   source: String? = nil, time: TimeInterval = 100) -> ChatMessage {
            let destination = thread ?? room
            var row = row(String(id), destination, time, "图片")
            let packet = picturePacket(id: id, from: samePacketThread ?? destination, to: account, source: source ?? direct)
            row.attachedImage = .init(variants: [.standard], protectedPacket: Data(packet))
            return row
        }
        let own = image(11), everyone = image(12, thread: other, source: all)
        let wrongRoom = image(13, samePacketThread: other)
        let ambiguous = image(14, source: nested)
        var alreadyIndexed = image(15)
        alreadyIndexed.mentionIDs = ["other_member"]
        let recalled = image(16)
        let directChat = image(17, thread: "fixture_peer")
        let wrongTime = image(18, time: 999)
        let plain = row("19", room, 100, "@backfill_owner typed manually")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [44], hasMore: false, messages: [
                own, everyone, wrongRoom, ambiguous, alreadyIndexed, recalled, directChat, wrongTime, plain
            ], deferred: [], recalls: [recalled.key])
        }
        let before = store.snapshot
        let diskBefore = disk.bytes
        let beforeIndex = store.localMentionCandidates()!
        let review = store.reviewLocalMentionBackfill()!
        precondition(Set(review.sources.map(\.key)) == [own.key, everyone.key, wrongRoom.key, ambiguous.key, wrongTime.key])
        let wrongAccount = DemoStore(liveAccount: "other_owner", disk: MentionHistoryDisk())
        let wrong = await wrongAccount.backfillLocalMentions(review, permitted: { true })
        precondition(wrong == .changed)
        var permittedChecks = 0
        let revoked = await store.backfillLocalMentions(review) {
            permittedChecks += 1
            return permittedChecks == 1
        }
        precondition(revoked == .changed && store.snapshot == before && disk.bytes == diskBefore)
        disk.rejectWrites = true
        let failed = await store.backfillLocalMentions(review, permitted: { true })
        precondition(failed == .storageUnavailable && store.snapshot == before && disk.bytes == diskBefore)
        precondition(store.localMentionCandidates() === beforeIndex && store.localMentionHistory().count == 0)
        disk.rejectWrites = false
        let result = await store.backfillLocalMentions(review, permitted: { true })
        precondition(result == .applied(2))
        var expected = before
        expected.messages[expected.messages.firstIndex { $0.key == own.key }!].mentionIDs = [account]
        expected.messages[expected.messages.firstIndex { $0.key == everyone.key }!].mentionIDs = ["notify@all"]
        precondition(store.snapshot == expected, "backfill must only change the two exact mention fields")
        let hits = store.localMentionHistory().items
        precondition(Set(hits.map(\.id)) == [own.key, everyone.key] && hits.allSatisfy(\.unread))
        precondition(DemoStore(liveAccount: account, disk: disk).localMentionHistory().count == 2)

        let saved = disk.bytes
        let retry = await store.backfillLocalMentions(store.reviewLocalMentionBackfill()!, permitted: { true })
        precondition(retry == .unchanged && disk.bytes == saved)
        print("Local mention backfill checks passed: retained source, exact account/room/date, recall, disk failure and atomic metadata-only write.")
    }

    private static func picturePacket(id: UInt64, from: String, to: String, source: String) -> [UInt8] {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value, encoded: [UInt8] = []
            while value >= 128 {
                encoded.append(UInt8(value & 127) | 128)
                value >>= 7
            }
            encoded.append(UInt8(value))
            return encoded
        }
        func uint(_ field: UInt64, _ value: UInt64) -> [UInt8] {
            varint(field << 3) + varint(value)
        }
        func bytes(_ field: UInt64, _ data: [UInt8]) -> [UInt8] {
            varint((field << 3) | 2) + varint(UInt64(data.count)) + data
        }
        func text(_ field: UInt64, _ value: String) -> [UInt8] { bytes(field, Array(value.utf8)) }
        let body = from.contains("@") ?
            "member:\n<msg><img cdnmidimgurl='fixture-picture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>" :
            "<msg><img cdnmidimgurl='fixture-picture' aeskey='000102030405060708090a0b0c0d0e0f'/></msg>"
        var result = uint(1, 1)
        result += bytes(2, text(1, from))
        result += bytes(3, text(1, to))
        result += uint(4, 3)
        result += bytes(5, text(1, body))
        result += uint(6, 0)
        result += uint(7, 0)
        result += bytes(8, uint(1, 0) + bytes(2, []))
        result += uint(9, 100)
        result += text(10, source)
        result += uint(12, id)
        return result
    }

    private static func row(_ id: String, _ thread: String, _ time: TimeInterval, _ body: String,
                            ids: [String]? = nil, sender: String? = nil, outgoing: Bool = false) -> ChatMessage {
        .init(id: id, threadID: thread, body: body, outgoing: outgoing, timestamp: time,
              mentionIDs: ids, groupSenderID: sender)
    }
}
