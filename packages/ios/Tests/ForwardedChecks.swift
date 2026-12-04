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
        // The iOS recall policy retains previously received content for read-only display.
        // It must never become a fresh expansion, forward or other write operation.
        precondition(reopened.retainedRecalledMessage(remote.key)?.attachedForward?.text == type)
        precondition(reopened.localReadMessage(remote.key, thread: remote.threadID) == nil)
        let text = ChatMessage(id: "110", threadID: "one", body: " first\nsecond ", outgoing: false, timestamp: 3)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [text], deferred: [])
        }
        precondition(reopened.reviewPlainForward(remote.key, to: "two") == nil)
        precondition(reopened.reviewPlainForward(only.key, to: "one") == nil)
        precondition(reopened.reviewPlainForward(text.key, to: "one") == nil)
        precondition(reopened.reviewPlainForward(text.key, to: "unknown") == nil)
        var secret = text
        secret.systemNoticeType = 10000
        precondition(reopened.forwardablePlainText(secret) == nil)
        let unverifiedGroup = ChatMessage(id: "112", threadID: "fixture@im.chatroom", body: "sender:\ntext", outgoing: false, timestamp: 3)
        precondition(reopened.forwardablePlainText(unverifiedGroup) == nil)
        let privateRecipient = PrivateThread(account: "fixture_self", peer: "two")
        let previousMode = privateRecipient.enabled
        privateRecipient.setEnabled(true)
        let privateReview = reopened.reviewPlainForward(text.key, to: "two")
        privateRecipient.setEnabled(previousMode)
        precondition(privateReview == nil)
        let pairing = ChatMessage(id: "113", threadID: "one", body: "XME1:fixture", outgoing: false, timestamp: 3)
        precondition(reopened.forwardablePlainText(pairing) == nil)
        let review = reopened.reviewPlainForward(text.key, to: "two")!
        precondition(review.text == text.body && reopened.permitsPlainForward(review))
        var calls = 0
        let driver = ForegroundReplyDriver(account: review.account) { intent in
            calls += 1
            precondition(intent.body == text.body && intent.confirmedRecipient == "two" && intent.mentions.isEmpty)
            let onDisk = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(onDisk.messages.last?.delivery?.phase == .submitting)
            precondition(onDisk.messages.last?.delivery?.manualForwardFingerprint == review.fingerprint)
            return .needsReview
        }
        let notAllowed = await reopened.submitPlainForward(review, using: driver, permitted: { false })
        disk.readOnly = true
        let notDurable = await reopened.submitPlainForward(review, using: driver, permitted: { true })
        disk.readOnly = false
        precondition(notAllowed == nil && notDurable == nil && calls == 0)
        let pending = await reopened.submitPlainForward(review, using: driver, permitted: { true })
        precondition(pending == .needsReview && calls == 1)
        let restart = DemoStore(liveAccount: review.account, disk: disk)
        let second = restart.reviewPlainForward(text.key, to: "two")!
        let replay = await restart.submitPlainForward(second, using: driver, permitted: { true })
        precondition(replay == nil && calls == 1)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [5], hasMore: false, messages: [], deferred: [], recalls: [text.key])
        }
        precondition(!restart.permitsPlainForward(review))
        let another = ChatMessage(id: "111", threadID: "one", body: "public", outgoing: false, timestamp: 4)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [6], hasMore: false, messages: [another], deferred: [])
        }
        let fresh = restart.reviewPlainForward(another.key, to: "two")!
        let accepting = ForegroundReplyDriver(account: review.account) { _ in calls += 1; return .accepted("200") }
        let confirmed = await restart.submitPlainForward(fresh, using: accepting, permitted: { true })
        let repeated = await restart.submitPlainForward(fresh, using: accepting, permitted: { true })
        precondition(confirmed == .accepted && repeated == nil && calls == 2)
        print("Forwarded checks passed: scoped retrieval, durable expansion, confirmed text forwarding, no ambiguous replay and recall.")
    }
}
