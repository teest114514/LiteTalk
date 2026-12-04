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
        func review(_ store: DemoStore, _ keys: [MessageKey], _ to: String = "two",
                    _ mode: ManualForwardMode = .separate, _ note: String = "") -> MessageForwardReview? {
            store.reviewMessageForward(keys: keys, to: to, mode: mode, title: "聊天记录", note: note)
        }
        precondition(review(reopened, [remote.key]) == nil && review(reopened, [only.key], "one") == nil)
        precondition(review(reopened, [text.key], "one") == nil && review(reopened, [text.key], "unknown") == nil)
        precondition(review(reopened, [text.key, text.key]) == nil)
        var secret = text
        secret.systemNoticeType = 10000
        precondition(reopened.forwardablePlainText(secret) == nil)
        let privateRecipient = PrivateThread(account: "fixture_self", peer: "two")
        let previousMode = privateRecipient.enabled
        privateRecipient.setEnabled(true)
        let privateReview = review(reopened, [text.key])
        privateRecipient.setEnabled(previousMode)
        precondition(privateReview == nil)
        let pairing = ChatMessage(id: "113", threadID: "one", body: "XME1:fixture", outgoing: false, timestamp: 3)
        precondition(reopened.forwardablePlainText(pairing) == nil)
        let another = ChatMessage(id: "111", threadID: "one", body: "next", outgoing: true, timestamp: 4)
        await reopened.refreshLive(authorized: { true }) { _ in
            .init(cursor: [5], hasMore: false, messages: [another], deferred: [])
        }
        let batch = review(reopened, [text.key, another.key], "two", .separate, "note")!
        precondition(batch.items.map(\.text) == [text.body, another.body] && batch.count == 3)
        var seen: [String] = []
        let driver: (TextSubmission, Bool) async -> TextSubmissionOutcome = { intent, combined in
            precondition(!combined && intent.confirmedRecipient == "two" && intent.mentions.isEmpty)
            precondition(reopened.ownsForwardHandoff(intent, review: batch))
            let onDisk = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(onDisk.messages.last?.delivery?.phase == .submitting)
            seen.append(intent.body)
            return seen.count == 1 ? .accepted("221") : .needsReview
        }
        let notAllowed = await reopened.submitMessageForward(batch, permitted: { false }, submit: driver)
        disk.readOnly = true
        let notDurable = await reopened.submitMessageForward(batch, permitted: { true }, submit: driver)
        disk.readOnly = false
        precondition(notAllowed == .init() && notDurable == .init() && seen.isEmpty)
        let partial = await reopened.submitMessageForward(batch, permitted: { true }, submit: driver)
        precondition(partial == .init(accepted: 1, outcome: .needsReview) && seen == [text.body,another.body])
        let restart = DemoStore(liveAccount: "fixture_self", disk: disk)
        let reordered = review(restart, [another.key,text.key])!
        let replay = await restart.submitMessageForward(reordered, permitted: { true }, submit: driver)
        precondition(replay.outcome == .needsReview && seen.count == 2)
        let uncertainItem = review(restart, [another.key])!
        let one = await restart.submitMessageForward(uncertainItem, permitted: { true }, submit: driver)
        precondition(one.outcome == .needsReview && seen.count == 2)
        let card = review(restart, [text.key, another.key], "two", .combine, "trailing")!
        precondition(card.items.map(\.sender) == ["one","fixture_self"] && card.count == 2)
        precondition(card.items.first?.wire["time_label"] as? String == "1970-01-01 00:00:03")
        var combinedHandoffs: [Bool] = []
        let accepted = await restart.submitMessageForward(card, permitted: { true }) { intent, combined in
            precondition(restart.ownsForwardHandoff(intent, review: card))
            combinedHandoffs.append(combined)
            return .accepted(combined ? "222" : "223")
        }
        precondition(accepted == .init(accepted: 2, outcome: .accepted) && combinedHandoffs == [true,false])
        let receipt = restart.snapshot.messages.first { $0.delivery?.serverID == "222" }!
        precondition(receipt.isLocalForwardPreview && receipt.delivery?.forwardBatch?.combinedCard == true)
        let repeated = await restart.submitMessageForward(card, permitted: { true }) { _,_ in preconditionFailure("duplicate send") }
        precondition(repeated.accepted == 0)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [6], hasMore: false, messages: [], deferred: [], recalls: [text.key])
        }
        precondition(!restart.permitsMessageForward(card) && review(restart,[text.key]) == nil)
        let pin = StaticLocationCard(latitude: 23.125, longitude: -50.5, name: "图书馆", address: "A & B",
                                     scale: 16, mapType: nil, poiId: "poi", coordinateSystem: "unknown")
        let web = LinkCard(kind: .link, title: "图书馆", summary: "开放时间", url: "https://example.com/library", source: nil, durationSeconds: nil)
        let pinRow = ChatMessage(id: "120", threadID: "one", body: "位置", outgoing: false, timestamp: 6, attachedLocation: pin)
        let webRow = ChatMessage(id: "121", threadID: "one", body: "链接卡片", outgoing: true, timestamp: 7, attachedLink: web)
        await restart.refreshLive(authorized: { true }) { _ in
            .init(cursor: [7], hasMore: false, messages: [pinRow,webRow], deferred: [])
        }
        let rich = review(restart, [pinRow.key,webRow.key])!
        precondition(rich.items.map(\.card) == [.location(pin),.web(web)])
        precondition(rich.items[0].wire["card"] != nil && rich.items[1].wire["card"] != nil)
        var sent: [ForwardCardKind] = []
        let done = await restart.submitMessageForward(rich, permitted: { true }) { intent, combined in
            precondition(!combined && restart.ownsForwardHandoff(intent, review: rich))
            let d = intent.delivery
            sent.append(d.forwardBatch!.card!)
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let row = saved.messages.last!
            precondition(row.delivery == d && (sent.count == 1 ? row.attachedLocation == pin : row.attachedLink == web))
            return .accepted(sent.count == 1 ? "230" : "231")
        }
        precondition(done.accepted == 2 && sent == [.location,.web])
        let restored = DemoStore(liveAccount: "fixture_self", disk: disk)
        let mixed = review(restored, [pinRow.key,webRow.key,another.key], "two", .combine)!
        precondition(mixed.items.count == 3 && mixed.body(at: 0) == "合并转发")
        let pending = await restored.submitMessageForward(mixed, permitted: { true }) { intent, combined in
            precondition(combined && restored.ownsForwardHandoff(intent, review: mixed)); return .needsReview
        }
        precondition(pending.outcome == .needsReview)
        let eligiblePhoto = ChatMessage(id: "125", threadID: "one", body: "图片", outgoing: false, timestamp: 8,
                                        attachedImage: .init(variants: [.standard], protectedPacket: packet))
        let thumbnail = ChatMessage(id: "126", threadID: "one", body: "图片", outgoing: false, timestamp: 9,
                                    attachedImage: .init(variants: [.thumbnail], protectedPacket: packet))
        await restored.refreshLive(authorized: { true }) { _ in
            .init(cursor: [8], hasMore: false, messages: [eligiblePhoto,thumbnail], deferred: [])
        }
        precondition(review(restored,[eligiblePhoto.key]) == nil && review(restored,[thumbnail.key],"two",.combine) == nil)
        let media = review(restored,[eligiblePhoto.key,pinRow.key],"two",.combine)!
        precondition(media.items[0].media?.kind == .photo && media.items[0].wire["media"] != nil && restored.permitsMessageForward(media))
        await restored.refreshLive(authorized: { true }) { _ in
            .init(cursor: [9], hasMore: false, messages: [], deferred: [], recalls: [eligiblePhoto.key])
        }
        precondition(!restored.permitsMessageForward(media))
        print("Forwarded checks passed: scoped retrieval, durable expansion, confirmed text forwarding, no ambiguous replay and recall.")
    }
}
