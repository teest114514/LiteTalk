import Foundation

private final class StreamingDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum AttachmentStreamingChecks {
    static func main() async throws {
        let account = "fixture_account"
        let disk = StreamingDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let total: UInt64 = 26 * 1024 * 1024
        let old = AttachedFile(name: "会议资料.zip", byteCount: total, protectedPacket: nil)
        let offer = AttachedFile(name: old.name, byteCount: total, protectedPacket: Data([1, 2, 3]))
        precondition(offer.isValid)
        precondition(AttachedFile(name: old.name, byteCount: AttachedFile.maxDownloadBytes, protectedPacket: Data([1])).isValid)
        precondition(!AttachedFile(name: old.name, byteCount: AttachedFile.maxDownloadBytes + 1, protectedPacket: Data([1])).isValid)
        let initial = ChatMessage(id: "44", threadID: "team@chatroom", body: "文件", outgoing: false, timestamp: 100, attachedFile: old)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [initial], deferred: [])
        }
        var enriched = initial
        enriched.attachedFile = offer
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [enriched], deferred: [])
        }
        precondition(store.file(for: initial.key) == offer && store.snapshot.cursor == [2])
        precondition(store.history(initial.threadID).count == 1 && store.unread(in: initial.threadID) == 1)
        let reopen = DemoStore(liveAccount: account, disk: disk)
        precondition(reopen.file(for: initial.key) == offer)
        await reopen.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [initial.key])
        }
        precondition(reopen.file(for: initial.key) == nil)
        precondition(reopen.snapshot.messages.first?.protectedAttachmentBytes == 0)

        // A real private staging file is empty, not preallocated to the advertised size.
        var pending: AttachmentStaging? = try AttachmentStaging(file: offer)
        let pendingURL = pending!.url
        precondition(pending!.currentBytes == 0 && !pending!.ready)
        precondition(!pending!.matches(.init(byteCount: total, sha256: String(repeating: "a", count: 64))))
        pending = nil
        precondition(!FileManager.default.fileExists(atPath: pendingURL.path))

        let small = AttachedFile(name: "示例.txt", byteCount: 5, protectedPacket: nil)
        var finished: AttachmentStaging? = try AttachmentStaging(file: small)
        let url = finished!.url
        try finished!.writeDemo(Data("hello".utf8))
        precondition(finished!.ready && finished!.currentBytes == 5)
        precondition(finished!.matches(.init(byteCount: 5, sha256: String(repeating: "a", count: 64))))
        precondition(!finished!.matches(.init(byteCount: 5, sha256: "invalid")))
        precondition(!finished!.matches(.init(byteCount: 4, sha256: String(repeating: "a", count: 64))))
        let written = try Data(contentsOf: url)
        precondition(written == Data("hello".utf8))
        finished = nil
        precondition(!FileManager.default.fileExists(atPath: url.path))
        print("Streaming attachment checks passed: incoming size boundary, compatible replay, recall, private staging, receipt matching and cleanup.")
    }
}
