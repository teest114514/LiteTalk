import Foundation

private final class AlertDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main
@MainActor
private enum ForegroundChatAlertChecks {
    static func main() async {
        if CommandLine.arguments.contains("--quick-reply-only") {
            await checkQuickReply()
            return
        }
        if CommandLine.arguments.contains("--badge-only") {
            await checkBadge()
            return
        }
        await checkNoticeDrain()
        let disk = AlertDisk()
        let account = "alerts_fixture"
        let peer = "direct_peer"
        let other = "other_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        let wall = Date.now
        let anchor = wall.addingTimeInterval(-16)
        let historic = row("120", from: peer, at: wall.addingTimeInterval(-600))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [historic], deferred: [])
        }
        precondition(store.foregroundChatAlertsEnabled && store.foregroundChatSoundEnabled)
        disk.rejectWrites = true
        precondition(!store.setForegroundChatSound(false) && store.foregroundChatSoundEnabled)
        disk.rejectWrites = false
        precondition(store.newestForegroundChatAlert(excluding: [], since: anchor, now: wall) == nil)
        precondition(store.rememberThreadPreferences(state(peer, muted: false), requested: peer))
        let at = Date.now
        let alert = row("121", from: peer, at: at)
        let outgoing = row("122", from: peer, at: at, outgoing: true)
        let unknown = row(alert.id, from: other, at: at)
        let before = Set(store.snapshot.messages.map(\.key))
        disk.rejectWrites = true
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [alert, outgoing, unknown], deferred: [])
        }
        precondition(store.newestForegroundChatAlert(excluding: before, since: anchor, now: at) == nil)
        disk.rejectWrites = false
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [alert, outgoing, unknown], deferred: [])
        }
        let selected = store.newestForegroundChatAlert(excluding: before, since: anchor, now: at)
        precondition(selected == alert.key || selected == unknown.key)
        precondition(store.threadPreferences(for: other) == nil)
        precondition(store.foregroundChatAlertTarget(unknown.key)?.1 == unknown.key &&
                     store.permitsForegroundChatSound(unknown.key) && !store.canReviewForegroundReply(unknown.key))
        precondition(store.permitsForegroundChatSound(alert.key) && !store.permitsForegroundChatSound(outgoing.key))
        precondition(store.rememberThreadPreferences(state(other, muted: true), requested: other))
        precondition(store.newestForegroundChatAlert(excluding: before, since: anchor, now: at) == alert.key)
        precondition(store.foregroundChatAlertTarget(unknown.key) == nil &&
                     !store.permitsForegroundChatSound(unknown.key))
        let monotonic = ContinuousClock.now
        var pacer = ForegroundChatSoundPacer()
        precondition(pacer.take(alert.key, at: monotonic))
        precondition(!pacer.take(unknown.key, at: monotonic + .seconds(1)))
        precondition(pacer.take(unknown.key, at: monotonic + .seconds(2)))
        precondition(!pacer.take(alert.key, at: monotonic + .seconds(3)))
        precondition(store.newestForegroundChatAlert(excluding: before.union([alert.key]), since: anchor, now: at) == nil)
        let unread = store.unreadCount
        precondition(store.foregroundChatAlertTarget(alert.key)?.1 == alert.key && store.unreadCount == unread)
        precondition(store.canReviewForegroundReply(alert.key, now: at))
        let later = at.addingTimeInterval(16 * 60)
        precondition(!store.canReviewForegroundReply(alert.key, now: later))
        let laterMessage = row("123", from: peer, at: later)
        let earlierCatchUp = row("124", from: peer, at: later.addingTimeInterval(-30))
        let knownLater = Set(store.snapshot.messages.map(\.key))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [laterMessage, earlierCatchUp], deferred: [])
        }
        precondition(store.newestForegroundChatAlert(excluding: knownLater, since: later, now: later) == laterMessage.key)
        precondition(store.newestForegroundChatAlert(excluding: knownLater.union([laterMessage.key]), since: later, now: later) == nil)
        precondition(store.permitsForegroundChatSound(laterMessage.key))
        precondition(store.setForegroundChatSound(false) && store.foregroundChatAlertTarget(laterMessage.key) != nil &&
                     !store.permitsForegroundChatSound(laterMessage.key))
        precondition(!DemoStore(liveAccount: account, disk: disk).foregroundChatSoundEnabled)
        precondition(store.setForegroundChatSound(true))
        let reader = UUID()
        store.observeNotificationReader(reader, thread: peer)
        precondition(store.foregroundChatAlertTarget(alert.key) == nil &&
                     !store.permitsForegroundChatSound(alert.key))
        store.removeNotificationReader(reader)
        precondition(store.foregroundChatAlertTarget(alert.key)?.1 == alert.key)
        precondition(store.rememberThreadPreferences(state(peer, muted: true), requested: peer))
        precondition(store.foregroundChatAlertTarget(alert.key) == nil &&
                     !store.permitsForegroundChatSound(alert.key))
        precondition(store.rememberThreadPreferences(state(peer, muted: false), requested: peer))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], recalls: [alert.key])
        }
        precondition(store.foregroundChatAlertTarget(alert.key) == nil &&
                     !store.permitsForegroundChatSound(alert.key))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.foregroundChatAlertsEnabled && reopened.foregroundChatSoundEnabled)
        precondition(reopened.setForegroundChatAlerts(false) && reopened.foregroundChatSoundEnabled)
        precondition(reopened.foregroundChatAlertTarget(laterMessage.key) == nil &&
                     !reopened.permitsForegroundChatSound(laterMessage.key))
        precondition(!DemoStore(liveAccount: account, disk: disk).foregroundChatAlertsEnabled)
        precondition(reopened.setForegroundChatSound(false) && !reopened.foregroundChatSoundEnabled)
        let wrongAccount = DemoStore(liveAccount: "foreign_fixture", disk: disk)
        precondition(!wrongAccount.foregroundChatAlertsEnabled && !wrongAccount.setForegroundChatAlerts(true) &&
                     !wrongAccount.foregroundChatSoundEnabled && !wrongAccount.setForegroundChatSound(true))
        print("Foreground chat alert checks passed: default banner and sound, persisted opt-out, committed-only arrivals, mute, focus, recall, and sound pacing.")
    }

    private static func checkNoticeDrain() async {
        let store = DemoStore(liveAccount: "notice_owner", disk: AlertDisk())
        let peer = "notice_peer"
        let now = Date.now
        let old = row("201", from: peer, at: now.addingTimeInterval(-30))
        let fresh = row("202", from: peer, at: now)
        let recalled = row("203", from: peer, at: now)
        var drain = ForegroundNoticeDrain()
        precondition(drain.committed(automatically: true, known: nil, hasMore: true) == nil)
        precondition(drain.committed(automatically: true, known: [old.key], hasMore: false) == nil)
        precondition(drain.committed(automatically: true, known: [], hasMore: true) == nil)
        precondition(drain.committed(automatically: false, known: [], hasMore: false) == nil)
        precondition(drain.committed(automatically: true, known: [old.key], hasMore: false) == [old.key])
        precondition(drain.committed(automatically: true, known: [], hasMore: true) == nil)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [old, fresh, recalled], deferred: [])
        }
        precondition(store.rememberThreadPreferences(state(peer, muted: false), requested: peer))
        let lookup = ContactChangePage(cursor: Data([1]), more: false,
                                       events: [.init(kind: .lookup, peer: peer)], deferred: [])
        precondition(store.applyContactChanges(lookup, since: store.snapshot))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [recalled.key])
        }
        let baseline = drain.committed(automatically: true, known: [old.key, fresh.key, recalled.key], hasMore: false)
        precondition(baseline == [])
        precondition(store.newestForegroundChatAlert(excluding: baseline!, since: now, now: now) == fresh.key)
        precondition(!store.canReviewForegroundReply(fresh.key, now: now))
        precondition(store.rememberThreadPreferences(state(peer, muted: true), requested: peer))
        guard case .skip(.muted) = store.foregroundChatAlertDecision(excluding: baseline!, since: now, now: now)
        else { preconditionFailure("a saved mute still wins over a pending directory lookup") }
    }

    private static func checkQuickReply() async {
        let disk = AlertDisk()
        let account = "reply_fixture", peer = "direct_peer", other = "other_peer"
        let store = DemoStore(liveAccount: account, disk: disk)
        let clock = ContinuousClock.now
        let current = row("1301", from: peer, at: .now)
        let sameID = row(current.id, from: other, at: .now)
        let recalled = row("1302", from: peer, at: .now)
        let outgoing = row("1303", from: peer, at: .now, outgoing: true)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [current, sameID, recalled, outgoing], deferred: [])
        }
        precondition(store.setForegroundChatAlerts(true))
        precondition(store.rememberThreadPreferences(state(peer, muted: false), requested: peer))
        let wall = Date.now
        let review = store.reviewForegroundReply(current.key, now: wall, at: clock)!
        let recallReview = store.reviewForegroundReply(recalled.key, now: wall, at: clock)!
        precondition(review.source == current.key)
        precondition(store.reviewForegroundReply(sameID.key, now: wall, at: clock) == nil)
        precondition(store.reviewForegroundReply(outgoing.key, now: wall, at: clock) == nil)
        precondition(!store.permitsForegroundReply(review, now: wall, at: review.deadline))
        precondition(ForegroundReplyReview.body(" \n ") == nil)
        precondition(ForegroundReplyReview.body("no\u{0}send") == nil)
        precondition(ForegroundReplyReview.body(String(repeating: "好", count: 1366)) == nil)
        precondition(ForegroundReplyReview.body(String(repeating: "a", count: 4096)) != nil)

        let unread = store.unreadCount
        var submissions: [String] = []
        let driver = ForegroundReplyDriver(account: account) { intent in
            precondition(intent.confirmedRecipient == peer && intent.delivery.recipient == peer)
            precondition(intent.body == "收到" && intent.quote == nil && intent.mentions.isEmpty && !intent.mentionEveryone)
            precondition(store.ownsForegroundReply(intent, review: review))
            precondition(!store.ownsForegroundReply(intent, review: recallReview))
            let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(persisted.messages.contains { $0.delivery == intent.delivery && $0.delivery?.phase == .submitting })
            submissions.append(intent.delivery.operation)
            return .needsReview
        }
        let foreignDriver = ForegroundReplyDriver(account: "other_account") { _ in
            preconditionFailure("foreign driver must not receive a submission")
        }
        @MainActor func submit(using driver: ForegroundReplyDriver, permitted: Bool = true,
                               instant: ContinuousClock.Instant = clock) async -> DeliveryPhase? {
            await store.submitForegroundReply("  收到 \n", review: review, using: driver,
                                              permitted: { permitted }, at: instant)
        }
        let foreign = await submit(using: foreignDriver)
        let inactive = await submit(using: driver, permitted: false)
        let expired = await submit(using: driver, instant: review.deadline)
        disk.rejectWrites = true
        let writeFailed = await submit(using: driver)
        disk.rejectWrites = false
        precondition(store.rememberThreadPreferences(state(peer, muted: true), requested: peer))
        let muted = await submit(using: driver)
        precondition(store.rememberThreadPreferences(state(peer, muted: false), requested: peer))
        precondition(foreign == nil && inactive == nil && expired == nil && writeFailed == nil &&
                     muted == nil && submissions.isEmpty && store.unreadCount == unread)
        let result = await submit(using: driver)
        let duplicate = await submit(using: driver)
        precondition(result == .needsReview && duplicate == nil && submissions == [review.operation])
        precondition(store.unreadCount == unread)
        let restored = DemoStore(liveAccount: account, disk: disk)
        precondition(restored.snapshot.messages.contains {
            $0.delivery?.operation == review.operation && $0.delivery?.phase == .needsReview
        })
        let resumed = await restored.submitForegroundReply("收到", review: review, using: driver, permitted: { true })
        precondition(resumed == nil && submissions == [review.operation])

        let recallDriver = ForegroundReplyDriver(account: account) { intent in
            precondition(store.ownsForegroundReply(intent, review: recallReview))
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [recalled.key])
            }
            precondition(!store.ownsForegroundReply(intent, review: recallReview))
            return .notSubmitted
        }
        let revoked = await store.submitForegroundReply("收到", review: recallReview, using: recallDriver, permitted: { true })
        precondition(revoked == .notSubmitted && !store.permitsForegroundReply(recallReview))
        precondition(store.localReadMessage(sameID.key, thread: other) != nil)
        print("Foreground quick reply checks passed: exact recipient, durable fence, expiry, recall, and no replay.")
    }

    private static func checkBadge() async {
        let disk = AlertDisk()
        let account = "badge_fixture", peer = "friend", muted = "quiet"
        let store = DemoStore(liveAccount: account, disk: disk)
        let now = Date()
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                row("1201", from: peer, at: now), row("1202", from: peer, at: now),
                row("1203", from: muted, at: now), row("1204", from: muted, at: now, outgoing: true)
            ], deferred: [])
        }
        precondition(!store.homeUnreadBadgeEnabled && store.homeUnreadBadgeCount == 0 && store.unreadCount == 3)
        precondition(!DemoStore().setHomeUnreadBadge(true))
        disk.rejectWrites = true
        precondition(!store.setHomeUnreadBadge(true) && !store.homeUnreadBadgeEnabled)
        disk.rejectWrites = false
        precondition(store.setHomeUnreadBadge(true) && store.homeUnreadBadgeCount == 3)
        precondition(store.rememberThreadPreferences(state(muted, muted: true), requested: muted))
        precondition(store.homeUnreadBadgeCount == 2 && store.unreadCount == 3)
        precondition(DemoStore(liveAccount: account, disk: disk).homeUnreadBadgeCount == 2)
        precondition(DemoStore(liveAccount: "foreign", disk: disk).homeUnreadBadgeCount == 0)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [],
                  recalls: [.init(threadID: peer, serverOrLocalID: "1201")])
        }
        // Recall replaces the body with a placeholder; it does not mark
        // the existing unread entry read in the owning inbox.
        precondition(store.homeUnreadBadgeCount == 2 && store.unreadCount == 3)
        store.markRead(peer)
        precondition(store.homeUnreadBadgeCount == 0 && store.unreadCount == 1)
        precondition(store.setHomeUnreadBadge(false) && !store.homeUnreadBadgeEnabled)

        var written: [Int] = []
        var inFlight: CheckedContinuation<Void, Never>?
        let updater = HomeUnreadBadgeUpdater { count in
            written.append(count)
            if count == 8 { await withCheckedContinuation { inFlight = $0 } }
        }
        func yieldUntil(_ ready: () -> Bool) async {
            for _ in 0..<100 where !ready() { await Task.yield() }
            precondition(ready())
        }
        updater.update(8)
        await yieldUntil { inFlight != nil }
        updater.update(9) // Coalesced with account disconnect while 8 is in flight.
        updater.update(0)
        inFlight?.resume()
        inFlight = nil
        await yieldUntil { written.count == 2 }
        precondition(written == [8, 0])
        updater.update(nil)
        await Task.yield()
        precondition(written == [8, 0], "backgrounding must not publish a different count")
        updater.update(0)
        await yieldUntil { written.count == 3 }
        updater.update(0)
        await Task.yield()
        precondition(written == [8, 0, 0], "reassert once after the foreground returns")
        print("Home unread badge checks passed: account opt-in, mute and recall, account isolation, and serialized clear.")
    }

    private static func state(_ thread: String, muted: Bool) -> ThreadPreferences {
        .init(thread: thread, version: String(repeating: "a", count: 64), pinned: false,
              muted: muted, groupFolded: nil, canPin: true, canMute: true)
    }

    private static func row(_ id: String, from peer: String, at time: Date, outgoing: Bool = false) -> ChatMessage {
        .init(id: id, threadID: peer, body: "synthetic", outgoing: outgoing, timestamp: time.timeIntervalSince1970)
    }
}
