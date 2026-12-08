import Foundation

private final class MessageDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum MessageProjectionChecks {
    static func main() async throws {
        let disk = MessageDisk()
        let store = DemoStore(liveAccount: "projection_test", disk: disk)
        let first = row("A", "10", "private older copy")
        let peer = row("B", "10", "separate conversation")
        let ids = [first, peer, row("A", "101", "first comment", quote: "10"),
                   row("B", "102", "second comment", quote: "10"),
                   row("C", "103", "missing comment", quote: "10")]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: ids, deferred: [])
        }
        precondition(store.preview(for: ids[2]) == .available("10", first.body))
        precondition(store.preview(for: ids[3]) == .available("10", peer.body))
        precondition(store.preview(for: ids[4]) == .missing)
        let notYetReceived = row("A", "55", "late plaintext")
        let replayOld = first
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [notYetReceived, replayOld], deferred: [],
                  recalls: [first.key, notYetReceived.key])
        }
        precondition(store.status == .updated(1))
        precondition(store.preview(for: ids[2]) == .recalled)
        precondition(store.preview(for: ids[3]) == .available("10", peer.body))
        precondition(store.history("A").filter { $0.body == "消息已撤回" }.count == 2)
        precondition(store.matchingChats("private older copy").isEmpty)
        let stored = String(data: disk.bytes!, encoding: .utf8)!
        precondition(!stored.contains(first.body) && !stored.contains(notYetReceived.body))
        let reopened = DemoStore(liveAccount: "projection_test", disk: disk)
        precondition(reopened.preview(for: ids[2]) == .recalled && reopened.snapshot.cursor == [2])

        // A failed second page must not leak the provisional recall to disk.
        let committed = disk.bytes
        await reopened.refreshLive(authorized: { true }) { cursor in
            if cursor == [2] {
                return .init(cursor: [3], hasMore: true, messages: [], deferred: [], recalls: [peer.key])
            }
            throw CocoaError(.fileReadUnknown)
        }
        precondition(reopened.status == .failed)
        precondition(reopened.preview(for: ids[3]) == .available("10", peer.body) && disk.bytes == committed)
        await checkCardRecallAndInvalidReplay()
        print("Quote and recall checks passed: same-thread previews, missing targets, redaction, out-of-order replays, restart, atomic rollback.")
    }

    static func checkCardRecallAndInvalidReplay() async {
        let disk = MessageDisk()
        let store = DemoStore(liveAccount: "card_test", disk: disk)
        let contact = SharedContactCard(username: "private_contact", nickname: "A shared name")
        let pin = StaticLocationCard(latitude: -12.5, longitude: 45.25, name: "A private park",
                                     address: "Sample address", scale: -2, mapType: "supplied", poiId: "fixture",
                                     coordinateSystem: "unknown")
        let a = ChatMessage(id: "21", threadID: "A", body: "联系人名片", outgoing: false,
                            timestamp: 1_700_000_000, attachedContact: contact)
        let b = ChatMessage(id: "22", threadID: "B", body: "位置", outgoing: false,
                            timestamp: 1_700_000_001, attachedLocation: pin)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [a, b], deferred: [])
        }
        precondition(store.displayBody(b) == "位置 · A private park")
        precondition(store.quoteOriginal(a.key) == nil && store.quoteOriginal(b.key) == nil)
        precondition(store.matchingChats("A private park").map(\.id) == ["B"])
        let before = disk.bytes
        for modified in [
            ChatMessage(id: "23", threadID: "A", body: "位置", outgoing: false, timestamp: b.timestamp,
                        attachedContact: contact, attachedLocation: pin),
            ChatMessage(id: "23", threadID: "A", body: "联系人名片", outgoing: false, timestamp: b.timestamp,
                        attachedContact: .init(username: "wrong user", nickname: nil)),
            ChatMessage(id: "23", threadID: "A", body: "位置", outgoing: false, timestamp: b.timestamp,
                        attachedLocation: .init(latitude: 91, longitude: 1, name: nil, address: nil, scale: nil,
                                                mapType: nil, poiId: nil, coordinateSystem: "unknown"))
        ] {
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [2], hasMore: false, messages: [modified], deferred: [])
            }
            precondition(store.status == .failed && disk.bytes == before)
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [a], deferred: [], recalls: [a.key, b.key])
        }
        let reopened = DemoStore(liveAccount: "card_test", disk: disk)
        precondition(reopened.history("A").first == a.redacted())
        precondition(reopened.history("B").first == b.redacted())
        precondition(reopened.matchingChats("private_").isEmpty && reopened.matchingChats("Sample address").isEmpty)
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains("A private park"))
        print("Static card checks passed: snapshot validation, search, recall and restart.")
    }

    static func row(_ thread: String, _ id: String, _ body: String, quote: String? = nil) -> ChatMessage {
        .init(id: id, threadID: thread, body: body, outgoing: false,
              timestamp: 1_700_000_000, quoteServerID: quote)
    }

    @MainActor
    static func desktopBeta2ProjectionChecks() async {
        let disk = MemoryDisk()
        let store = DemoStore(liveAccount: "beta2_self", disk: disk)
        let uploading = ChatMessage(
            id: "801",
            threadID: "A",
            body: "文件",
            outgoing: false,
            timestamp: 1_700_000_100,
            attachedFile: AttachedFile(name: "report.pdf", byteCount: 4096, protectedPacket: nil, uploading: true)
        )
        let channelsCard = ChatMessage(
            id: "802",
            threadID: "A",
            body: "视频号名片",
            outgoing: false,
            timestamp: 1_700_000_101,
            attachedContact: SharedContactCard(
                username: "v2_finder@finder",
                nickname: "示例视频号",
                cardKind: "channels",
                canAddFriend: false
            )
        )
        let groupNote = ChatMessage(
            id: "803",
            threadID: "room@chatroom",
            body: "周五聚餐\n\n1. Alice",
            outgoing: false,
            timestamp: 1_700_000_102,
            attachedGroupNote: GroupNotePayload(
                noteId: "note_1",
                title: "周五聚餐",
                format: "姓名",
                extra: nil,
                authorId: "peer",
                entries: [GroupNoteEntry(senderId: "peer", createdAt: 1_700_000_102, text: "Alice")],
                complete: true
            )
        )
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [uploading, channelsCard, groupNote], deferred: [])
        }
        precondition(store.history("A").count == 2)
        precondition(store.history("A")[0].attachedFile?.uploading == true)
        precondition(store.history("A")[1].attachedContact?.cardKind == "channels")
        precondition(store.history("room@chatroom")[0].attachedGroupNote?.noteId == "note_1")

        let completed = ChatMessage(
            id: "804",
            threadID: "A",
            body: "文件",
            outgoing: false,
            timestamp: 1_700_000_105,
            attachedFile: AttachedFile(name: "report.pdf", byteCount: 4096, protectedPacket: Data([1, 2, 3])),
            overwriteNewMsgId: "801"
        )
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [completed], deferred: [])
        }
        precondition(store.history("A").count == 2)
        precondition(store.history("A")[0].id == "804")
        precondition(store.history("A")[0].attachedFile?.uploading == nil)

        // Late/out-of-order notice for already-completed file must be dropped.
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [uploading], deferred: [])
        }
        precondition(store.history("A").count == 2)

        // Recall targeting the replaced upload notice ID within 300s redirects to the completed file.
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], recalls: [uploading.key])
        }
        precondition(store.isRecalled(completed.key))

        // Batch ZIP export (#921).
        if let zipURL = try? MessageBatchExporter.exportArchive(
            chatTitle: "TestChat",
            messages: [channelsCard, groupNote],
            store: store,
            mediaURLForMessage: { _ in nil }
        ) {
            precondition(FileManager.default.fileExists(atPath: zipURL.path))
            try? FileManager.default.removeItem(at: zipURL)
        }
    }
}
