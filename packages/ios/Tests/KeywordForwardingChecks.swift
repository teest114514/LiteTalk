import Foundation

private final class ForwardingDisk: InboxPersistence {
    var bytes: Data?
    var reject = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum KeywordForwardingChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--history-only") {
            try await checkWebhook(clock: Date(timeIntervalSince1970: 1_800_000_000))
            return
        }
        if CommandLine.arguments.contains("--native-test-only") {
            await checkNativeRecipientTest()
            return
        }
        precondition(KeywordForwardRule.words(in: " Urgent，urgent;展览| urgent ") == ["Urgent", "展览"])
        precondition(KeywordForwardRule.words(in: String(repeating: "词", count: 99)) == nil)
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let account = "forward_fixture"
        let from = "source_peer"
        let target = "allowed_recipient"
        let other = "other_peer"
        let disk = ForwardingDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let earlier = [
            row("600", from, clock.addingTimeInterval(-50), "Old source"),
            row("601", target, clock.addingTimeInterval(-50), "Known recipient"),
            row("602", other, clock.addingTimeInterval(-50), "Known other")
        ]
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: earlier, deferred: [])
        }
        let initial = Set(store.snapshot.messages.map(\.key))
        let revision = UUID()
        let active = KeywordForwardRule(revision: revision, enabledAt: clock.addingTimeInterval(-10),
                                        forwardAll: false, words: ["URGENT"], sources: [from], targets: [from, target])
        precondition(store.keywordForwardCandidates(excluding: [], liveSince: clock, now: clock).isEmpty)
        precondition(!store.setKeywordForwardRule(.init(revision: UUID(), enabledAt: clock, forwardAll: true,
                                                      words: [], sources: [], targets: ["unknown_recipient"])))
        precondition(store.setKeywordForwardRule(active))
        let match = row("603", from, clock, "Project update")
        let fromKeyword = row("604", other, clock, "An urgent note")
        let unrelated = row("605", other, clock, "unrelated")
        let oldMatch = row("606", from, clock.addingTimeInterval(-130), "old match")
        let loop = row("607", from, clock, "member:\n" + KeywordForwardRule.prefix + " try again")
        let outgoing = row("608", from, clock, "urgent", outgoing: true)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [match, fromKeyword, unrelated, oldMatch, loop, outgoing], deferred: [])
        }
        let candidates = store.keywordForwardCandidates(excluding: initial, liveSince: clock, now: clock)
        precondition(candidates.count == 3 && candidates.allSatisfy { $0.source.key == match.key || $0.source.key == fromKeyword.key })
        let item = candidates.first { $0.source.key == match.key }!
        precondition(item.recipient == target)
        precondition(store.keywordForwardCandidates(excluding: initial.union([match.key]), liveSince: clock, now: clock)
            .allSatisfy { $0.source.key != match.key })
        var dispatches = 0
        let wrongAccount = KeywordForwardDriver(account: "wrong") { _ in
            preconditionFailure("A foreign driver must not receive any payload")
        }
        let refused = await store.submitKeywordForward(item, using: wrongAccount, now: clock)
        precondition(refused == nil)
        let driver = KeywordForwardDriver(account: account) { intent in
            dispatches += 1
            precondition(intent.confirmedRecipient == target)
            precondition(intent.body.contains("Project update") && store.ownsKeywordForward(intent, for: item, now: clock))
            let data = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(data.messages.contains { $0.delivery == intent.delivery && $0.delivery?.phase == .submitting })
            return .needsReview
        }
        disk.reject = true
        let diskFailure = await store.submitKeywordForward(item, using: driver, now: clock)
        precondition(diskFailure == nil && dispatches == 0)
        disk.reject = false
        let sent = await store.submitKeywordForward(item, using: driver, now: clock)
        precondition(sent == .needsReview && dispatches == 1)
        let duplicate = await store.submitKeywordForward(item, using: driver, now: clock)
        precondition(duplicate == nil && dispatches == 1)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.snapshot.keywordForwardRule == active)
        let afterRestart = await reopened.submitKeywordForward(item, using: driver, now: clock)
        precondition(afterRestart == nil && dispatches == 1)

        let pending = candidates.first { $0.source.key == fromKeyword.key && $0.recipient == target }!
        let unsettled = KeywordForwardDriver(account: account) { intent in
            precondition(store.ownsKeywordForward(intent, for: pending, now: clock))
            precondition(store.setKeywordForwardRule(.init(revision: UUID(), enabledAt: nil, forwardAll: false,
                                                          words: [], sources: [], targets: [])))
            precondition(!store.ownsKeywordForward(intent, for: pending, now: clock))
            return .notSubmitted
        }
        let stopped = await store.submitKeywordForward(pending, using: unsettled, now: clock)
        precondition(stopped == .notSubmitted)
        precondition(store.keywordForwardCandidates(excluding: initial, liveSince: clock, now: clock).isEmpty)
        try await checkWebhook(clock: clock)
        print("Keyword forwarding checks passed: scoped WeChat and Webhook routes, durable claims, no replay, and pause before wire.")
    }

    private static func checkNativeRecipientTest() async {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let account = "forward_fixture", recipient = "allowed_recipient", other = "other_peer"
        let disk = ForwardingDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                row("801", recipient, clock, "private original text"),
                row("802", other, clock, "different peer")
            ], deferred: [])
        }
        let rule = KeywordForwardRule(revision: UUID(), enabledAt: nil, forwardAll: true,
                                      words: [], sources: [], targets: [recipient])
        precondition(store.setKeywordForwardRule(rule))
        precondition(store.keywordTestRecipients == [recipient] && store.reviewKeywordTest(to: other, now: clock) == nil)
        let review = store.reviewKeywordTest(to: recipient, now: clock)!
        var submissions = 0
        let driver = KeywordForwardDriver(account: account) { intent in
            submissions += 1
            precondition(intent.confirmedRecipient == recipient && intent.body == KeywordForwardTest.body)
            precondition(!intent.body.contains("private original text") && intent.mentions.isEmpty && intent.quote == nil)
            precondition(store.ownsKeywordTest(intent, review: review, now: clock))
            let checkpoint = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            let persisted = checkpoint.messages.first { $0.delivery?.operation == review.operation }
            precondition(persisted?.delivery?.phase == .submitting)
            precondition(persisted?.delivery?.keywordTestRevision == rule.revision)
            return .needsReview
        }
        let wrongDriver = KeywordForwardDriver(account: "other_owner") { _ in
            preconditionFailure("a driver for another account must not receive the test")
        }
        let wrong = await store.submitKeywordTest(review, using: wrongDriver, permitted: { true }, now: clock)
        let expired = await store.submitKeywordTest(review, using: driver, permitted: { true }, now: clock.addingTimeInterval(91))
        let revoked = await store.submitKeywordTest(review, using: driver, permitted: { false }, now: clock)
        precondition(wrong == nil && expired == nil && revoked == nil && submissions == 0)
        disk.reject = true
        let failed = await store.submitKeywordTest(review, using: driver, permitted: { true }, now: clock)
        disk.reject = false
        precondition(failed == nil && submissions == 0)

        let outcome = await store.submitKeywordTest(review, using: driver, permitted: { true }, now: clock)
        precondition(outcome == .needsReview && submissions == 1 && store.snapshot.keywordForwardRule == rule)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let duplicate = await reopened.submitKeywordTest(review, using: driver, permitted: { true },
                                                        now: clock.addingTimeInterval(11))
        let tooSoon = await reopened.submitKeywordTest(reopened.reviewKeywordTest(to: recipient, now: clock)!, using: driver,
                                                      permitted: { true }, now: clock)
        precondition(duplicate == nil && tooSoon == nil && submissions == 1)

        let nextTime = clock.addingTimeInterval(11)
        let next = store.reviewKeywordTest(to: recipient, now: nextTime)!
        let replaced = KeywordForwardRule(revision: UUID(), enabledAt: nil, forwardAll: true,
                                          words: [], sources: [], targets: [other])
        let interrupted = KeywordForwardDriver(account: account) { intent in
            precondition(store.ownsKeywordTest(intent, review: next, now: nextTime))
            precondition(store.setKeywordForwardRule(replaced))
            precondition(!store.ownsKeywordTest(intent, review: next, now: nextTime))
            return .notSubmitted
        }
        let stopped = await store.submitKeywordTest(next, using: interrupted, permitted: { true }, now: nextTime)
        precondition(stopped == .notSubmitted && store.keywordTestRecipients == [other])
        let testTask = store.snapshot.messages.first { $0.delivery?.operation == next.operation }!
        precondition(testTask.delivery?.isDefinitivelyFailedUserText(testTask) == false)
        let receipts = store.keywordDeliveryHistory(channel: .wechat)
        precondition(receipts.count == 2 && receipts.allSatisfy { $0.isTest && $0.origin == nil })
        precondition(receipts.map(\.state) == [.notSubmitted, .needsReview])
        let active = rule.activated(at: clock)
        precondition(!active.matches(row("803", other, clock, KeywordForwardTest.body),
                                    text: KeywordForwardTest.body, liveSince: clock, now: clock))
        print("Keyword recipient test checks passed: exact recipient, local confirmation, fixed text, durable claim, revoked scope and no replay.")
    }

    private static func checkWebhook(clock: Date) async throws {
        let url = "https://hook.example/receive"
        let alternate = "https://hook.example/different"
        let account = "webhook_fixture"
        let peer = "source_peer", target = "target_peer"
        let unrelated = row("702", peer, clock, "unrelated")
        let old = row("701", peer, clock.addingTimeInterval(-200), "urgent private history")
        let first = row("703", peer, clock, "urgent " + String(repeating: "字", count: 300))
        let second = row("704", peer, clock, "urgent update")
        let disk = ForwardingDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        precondition(KeywordWebhookTarget.valid(url))
        precondition(!KeywordWebhookTarget.valid("http://hook.example/receive"))
        precondition(!KeywordWebhookTarget.valid("https://user@hook.example/receive"))
        precondition(!KeywordWebhookTarget.valid("https://hook.example/receive?key=value"))
        let hook = KeywordForwardRule(revision: UUID(), enabledAt: clock.addingTimeInterval(-2), forwardAll: false,
                                      words: ["URGENT"], sources: [], targets: [], webhookURL: url)
        precondition(store.setKeywordForwardRule(hook))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                old, unrelated, first, second, row("705", target, clock, "known recipient")
            ], deferred: [])
        }
        precondition(store.keywordForwardCandidates(excluding: [], liveSince: clock, now: clock).isEmpty)
        precondition(store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [alternate], now: clock).isEmpty)
        let items = store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [url], now: clock)
        precondition(Set(items.map(\.source.key)) == [first.key, second.key])
        let item = items.first { $0.source.key == first.key }!
        let never: (KeywordWebhookReceipt, KeywordWebhookMessage, () -> Bool) async -> KeywordWebhookPhase = { _, _, _ in
            preconditionFailure("unapproved, unsaved or replayed webhook reached the driver")
        }
        let noRoute = await store.submitKeywordWebhook(item, approvedURLs: [alternate], permitted: { true }, now: { clock }, send: never)
        precondition(noRoute == nil)
        let nextApproval = String(repeating: "a", count: 32)
        let rotated = String(repeating: "b", count: 32)
        precondition(store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [url],
                                                    approval: nextApproval, now: clock).isEmpty)
        var reviewed = hook
        reviewed.webhookApproval = nextApproval
        precondition(store.setKeywordForwardRule(reviewed))
        precondition(store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [url],
                                                    approval: nextApproval, now: clock).count == 2)
        precondition(store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [url],
                                                    approval: rotated, now: clock).isEmpty)
        let oldConsent = await store.submitKeywordWebhook(item, approvedURLs: [url], approval: rotated,
                                                          permitted: { true }, now: { clock }, send: never)
        precondition(oldConsent == nil && store.snapshot.keywordWebhookReceipts == nil)
        precondition(store.setKeywordForwardRule(hook))
        disk.reject = true
        let notSaved = await store.submitKeywordWebhook(item, approvedURLs: [url], permitted: { true }, now: { clock }, send: never)
        precondition(notSaved == nil)
        disk.reject = false
        let uncertain = await store.submitKeywordWebhook(item, approvedURLs: [url], permitted: { true }, now: { clock }) { claim, message, allowed in
            precondition(allowed() && claim.url == url)
            precondition(message.key == first.key && message.sender == peer && message.matched == "URGENT")
            precondition(message.excerpt.unicodeScalars.count == 240 && message.createdAt == UInt32(clock.timeIntervalSince1970))
            let snapshot = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(snapshot.keywordWebhookReceipts == [claim])
            return .needsReview
        }
        precondition(uncertain == .needsReview)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let repeated = await reopened.submitKeywordWebhook(item, approvedURLs: [url], permitted: { true }, now: { clock }, send: never)
        precondition(repeated == nil)

        let next = items.first { $0.source.key == second.key }!
        let revoked = await store.submitKeywordWebhook(next, approvedURLs: [url], permitted: { true }, now: { clock }) { _, _, allowed in
            precondition(allowed())
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [second.key])
            }
            precondition(!allowed())
            return .notSubmitted
        }
        precondition(revoked == .notSubmitted && store.snapshot.keywordWebhookReceipts?.count == 2)
        precondition(store.keywordWebhookCandidates(excluding: [], liveSince: clock, approvedURLs: [url], now: clock).isEmpty)

        let both = KeywordForwardRule(revision: UUID(), enabledAt: clock.addingTimeInterval(-2), forwardAll: false,
                                      words: ["URGENT"], sources: [], targets: [target], webhookURL: url)
        precondition(store.setKeywordForwardRule(both))
        let attemptTime = clock.addingTimeInterval(1)
        let wechat = store.keywordForwardCandidates(excluding: [], liveSince: clock, now: attemptTime).first!
        let driver = KeywordForwardDriver(account: account) { intent in
            precondition(store.ownsKeywordForward(intent, for: wechat, now: attemptTime))
            return .accepted("899")
        }
        let acceptance = await store.submitKeywordForward(wechat, using: driver, now: attemptTime)
        precondition(acceptance == .accepted)
        let saved = disk.bytes
        let history = store.keywordDeliveryHistory()
        precondition(history.count == 3 && history.first?.channel == .wechat && history.first?.target == target)
        precondition(history.allSatisfy { $0.matched == "URGENT" })
        precondition(store.keywordDeliveryHistory(channel: .webhook).count == 2)
        precondition(store.keywordDeliveryHistory(state: .accepted).map(\.target) == [target])
        precondition(store.keywordDeliveryHistory(state: .needsReview).first?.origin == first.key)
        precondition(store.keywordDeliveryHistory(query: "hook.example").count == 2)
        precondition(store.keywordDeliveryRecord(history[0].id)?.target == target)
        precondition(store.keywordDeliveryRecord(.webhook(UUID())) == nil)
        precondition(store.keywordDeliveryRecord(history[2].id)?.id == history[2].id)
        precondition(store.keywordDeliveryHistory(query: peer, limit: 1).first?.id == history.first?.id)
        precondition(store.keywordDeliverySourcePreview(first.key)?.unicodeScalars.count == 240)
        precondition(store.keywordDeliverySourcePreview(second.key) == nil && disk.bytes == saved)
        let foreign = DemoStore(liveAccount: "different_account", disk: ForwardingDisk())
        precondition(foreign.keywordDeliveryHistory().isEmpty && foreign.keywordDeliverySourcePreview(first.key) == nil)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [first.key])
        }
        precondition(store.keywordDeliverySourcePreview(first.key) == nil)
        precondition(store.keywordDeliveryHistory().count == 3, "recall removes previews, not delivery evidence")
        var legacy = store.snapshot
        legacy.keywordWebhookReceipts?[0].matched = nil
        let oldDisk = ForwardingDisk()
        try oldDisk.save(JSONEncoder().encode(legacy))
        precondition(DemoStore(liveAccount: account, disk: oldDisk).keywordDeliveryHistory().count == 3)
        print("Keyword delivery history passed: channels, outcomes, filters, older receipts and recall-safe previews.")
    }

    private static func row(_ id: String, _ thread: String, _ time: Date, _ body: String,
                            outgoing: Bool = false) -> ChatMessage {
        .init(id: id, threadID: thread, body: body, outgoing: outgoing, timestamp: time.timeIntervalSince1970)
    }
}
