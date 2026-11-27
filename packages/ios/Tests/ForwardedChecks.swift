import Foundation

private final class ForwardDisk: InboxPersistence {
    var bytes: Data?
    var readOnly = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum ForwardedChecks {
    static func main() async throws {
        let disk = ForwardDisk()
        let store = DemoStore(liveAccount: "fixture_self", disk: disk)
        let packet = Data("synthetic retained payload".utf8)
        let stub = ForwardedRecord(title: "转发记录", summary: "待加载", transcript: nil, truncated: false,
                                  locatorHash: ForwardedRecord.hash(packet), protectedPacket: packet)
        let invalid = ForwardedRecord(title: "转发记录", summary: "待加载", transcript: nil, truncated: false,
                                     locatorHash: ForwardedRecord.hash(Data()), protectedPacket: packet)
        precondition(stub.isValid && !invalid.isValid)
        let inline = ForwardedRecord(title: "内嵌", summary: nil, transcript: "甲: 你好\n乙: [Photo]", truncated: true,
                                    locatorHash: nil, protectedPacket: nil)
        let remote = ChatMessage(id: "8", threadID: "one", body: "合并转发", outgoing: false, timestamp: 2, attachedForward: stub)
        let only = ChatMessage(id: "8", threadID: "two", body: "合并转发", outgoing: false, timestamp: 2, attachedForward: inline)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [remote, only], deferred: [])
        }
        precondition(store.forwarded(for: remote.key) == stub && store.forwarded(for: only.key) == inline)
        precondition(store.quoteOriginal(remote.key) == nil)
        let type = ForwardedText(transcript: "A: test\nB: [Sticker]", truncated: false)
        precondition(type.isValid)
        precondition(!ForwardedText(transcript: String(repeating: "x", count: 65_537), truncated: false).isValid)
        precondition(!store.retainForwarded(type, for: only.key, expected: stub))
        precondition(!store.retainForwarded(type, for: remote.key, expected: invalid))
        disk.readOnly = true
        precondition(!store.retainForwarded(type, for: remote.key, expected: stub) && store.forwarded(for: remote.key) == stub)
        disk.readOnly = false
        precondition(store.retainForwarded(type, for: remote.key, expected: stub))
        precondition(store.forwarded(for: remote.key)?.text == type)
        let reopened = DemoStore(liveAccount: "fixture_self", disk: disk)
        precondition(reopened.forwarded(for: remote.key)?.protectedPacket == nil)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [remote], deferred: [])
        }
        precondition(reopened.snapshot.cursor == [2] && reopened.forwarded(for: remote.key)?.text == type)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [remote.key])
        }
        precondition(reopened.forwarded(for: remote.key) == nil && reopened.forwarded(for: only.key) == inline)
        precondition(!reopened.retainForwarded(type, for: remote.key, expected: stub))
        precondition(!String(decoding: disk.bytes!, as: UTF8.self).contains("B: [Sticker]"))
        print("Forwarded checks passed: scoped retrieval, durable expansion, replay and recall.")
    }
}
