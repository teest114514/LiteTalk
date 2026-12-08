import Foundation

private final class LiveMemoryDisk: InboxPersistence {
    var bytes: Data?
    var failWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if failWrites { throw CocoaError(.fileWriteUnknown) }
        bytes = data
    }
}

@MainActor
@main
private enum LiveBridgeChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--foreground-only") {
            try checkForegroundPlan()
            await checkForegroundWake()
            return
        }
        precondition(NativeWorkspace.provisioned() == nil)
        precondition(NativeWorkspace(profile: Data("{}".utf8)) == nil)
        let malformed = NativeWorkspace(profile: Data(#"{"account":"isolated_test"}"#.utf8))!
        malformed.setForeground(true)
        await malformed.begin()
        precondition(malformed.phase == .failed("无法启动授权连接") && malformed.inbox == nil)
        let deviceLocal = NativeWorkspace(profile: Data(#"{"account":"isolated_test"}"#.utf8), installation: UUID())!
        deviceLocal.setForeground(true)
        precondition(deviceLocal.receptionState == nil && deviceLocal.phase == .idle)
        deviceLocal.setForeground(false)
        await deviceLocal.readRememberedLogin()
        await deviceLocal.resume()
        precondition(!deviceLocal.savedOnDevice && !deviceLocal.vaultBusy && deviceLocal.phase == .idle && deviceLocal.inbox == nil)
        await deviceLocal.forgetLogin()
        precondition(deviceLocal.vaultMessage != nil && deviceLocal.inbox == nil)

        let disk = LiveMemoryDisk()
        let store = DemoStore(liveAccount: "isolated_test", disk: disk)
        precondition(store.snapshot.account == "isolated_test" && store.chats.isEmpty)
        let message = ChatMessage(id: "22", threadID: "peer", body: "controlled row",
                                  outgoing: false, timestamp: 1_700_000_000)
        var next = 0
        await store.refreshLive(authorized: { true }) { cursor in
            defer { next += 1 }
            if next == 0 {
                precondition(cursor.isEmpty)
                return .init(cursor: [1], hasMore: true, messages: [message], deferred: [])
            }
            precondition(cursor == [1])
            return .init(cursor: [2], hasMore: false, messages: [message], deferred: [])
        }
        precondition(store.status == .updated(1) && store.history("peer") == [message])
        precondition(store.snapshot.cursor == [2] && store.unread(in: "peer") == 1)
        let committed = disk.bytes
        var authorized = true
        await store.refreshLive(authorized: { authorized }) { _ in
            authorized = false
            return .init(cursor: [4], hasMore: false, messages: [], deferred: [])
        }
        precondition(disk.bytes == committed && store.snapshot.cursor == [2])

        await store.refreshLive(authorized: { true }) { _ in
            store.markRead("peer")
            return .init(cursor: [3], hasMore: false, messages: [], deferred: [])
        }
        precondition(store.status == .failed && store.unread(in: "peer") == 0 && store.snapshot.cursor == [2])
        let foreign = DemoStore(liveAccount: "other", disk: disk)
        precondition(foreign.status == .failed && foreign.chats.isEmpty)
        try checkForegroundPlan()
        await checkForegroundWake()
        await checkReceiveDiagnostics()
        try await checkContactChanges()
        try await checkLogoutJournal()
        print("Live bridge checks passed: cross-ABI profile rejection, isolated inbox, paged commits, revoked reply and concurrent edit fences.")
    }

    static func checkForegroundPlan() throws {
        let notice = try JSONDecoder().decode(ForegroundPushSnapshot.self,
            from: Data(#"{"state":"listening","messages_pending":true}"#.utf8))
        let now = ContinuousClock.now
        let time = { (seconds: Int) in now.advanced(by: .seconds(seconds)) }
        var plan = ForegroundInboxPlan()
        plan.observe(notice, at: now)
        precondition(!plan.shouldRefresh(at: now, busy: true) && plan.pending)
        precondition(plan.shouldRefresh(at: now, busy: false))
        plan.completed(false, at: now)
        precondition(!plan.shouldRefresh(at: time(11), busy: false) && plan.pending)
        precondition(plan.shouldRefresh(at: time(12), busy: false))
        var busyLink = plan
        busyLink.completed(false, at: time(12))
        precondition(!busyLink.shouldRefresh(at: time(35), busy: false))
        precondition(busyLink.shouldRefresh(at: time(36), busy: false))
        plan.completed(true, at: time(12))
        precondition(!plan.pending)
        plan.observe(notice, at: time(13))
        precondition(!plan.shouldRefresh(at: time(13), busy: false))
        precondition(plan.shouldRefresh(at: time(14), busy: false))
        plan.completed(true, at: time(14))

        let listening = ForegroundPushSnapshot(state: .listening, messagesPending: false)
        plan.observe(listening, at: time(60))
        precondition(!plan.shouldRefresh(at: time(60), busy: false))
        precondition(!plan.shouldHeartbeat(at: time(60), busy: false), "a healthy long link needs no short heartbeat")
        let reconnect = ForegroundPushSnapshot(state: .reconnecting, messagesPending: false)
        plan.observe(reconnect, at: time(61))
        precondition(!plan.shouldRefresh(at: time(61), busy: false), "a disconnect is not a message hint")
        precondition(!plan.shouldHeartbeat(at: time(61), busy: true))
        precondition(plan.shouldHeartbeat(at: time(61), busy: false))
        plan.completeHeartbeat(.received(.init(messagesPending: false, nextSeconds: 9)), at: time(61))
        precondition(!plan.pending && !plan.shouldHeartbeat(at: time(69), busy: false))
        precondition(plan.shouldHeartbeat(at: time(70), busy: false))
        plan.completeHeartbeat(.received(.init(messagesPending: true, nextSeconds: 9)), at: time(70))
        precondition(plan.shouldRefresh(at: time(70), busy: false) && !plan.shouldHeartbeat(at: time(70), busy: false))
        plan.completed(true, at: time(70))
        plan.observe(listening, at: time(71))
        precondition(!plan.shouldHeartbeat(at: time(100), busy: false), "recovering the long link cancels backup")

        let polling = try JSONDecoder().decode(ForegroundPushSnapshot.self,
            from: Data(#"{"state":"polling","messages_pending":false}"#.utf8))
        var backup = ForegroundInboxPlan()
        backup.observe(polling, at: now)
        precondition(backup.shouldHeartbeat(at: now, busy: false) && !backup.pending)
        var offset = 0
        for delay in [5, 10, 20, 40, 60, 60] {
            backup.completeHeartbeat(.failed, at: time(offset))
            precondition(!backup.pending && !backup.shouldHeartbeat(at: time(offset + delay - 1), busy: false))
            offset += delay
            precondition(backup.shouldHeartbeat(at: time(offset), busy: false))
        }
        backup.completeHeartbeat(.received(.init(messagesPending: false, nextSeconds: 999)), at: time(offset))
        precondition(!backup.shouldHeartbeat(at: time(offset + 29), busy: false))
        precondition(backup.shouldHeartbeat(at: time(offset + 30), busy: false))

        var starting = ForegroundInboxPlan()
        let handshake = ForegroundPushSnapshot(state: .starting, messagesPending: false)
        starting.observe(handshake, at: now)
        precondition(!starting.shouldHeartbeat(at: time(9), busy: false))
        precondition(starting.shouldHeartbeat(at: time(10), busy: false) && !starting.pending,
                     "a stuck handshake uses the backup heartbeat, not an empty sync")
        var initial = ForegroundInboxPlan()
        initial.observe(handshake, hasCursor: false, at: now)
        precondition(initial.shouldRefresh(at: now, busy: false) && initial.quietCatchUp)
        initial.completed(true, at: now)
        initial.observe(handshake, hasCursor: false, at: time(2))
        precondition(!initial.pending, "even an empty successful baseline is not fetched in a loop")
        var resumed = ForegroundInboxPlan(catchUpOnReturn: true)
        resumed.observe(handshake, at: now)
        precondition(resumed.shouldRefresh(at: now, busy: false) && !resumed.shouldHeartbeat(at: now, busy: false))
        resumed.completed(true, backlog: true, at: now)
        precondition(resumed.shouldRefresh(at: time(2), busy: false), "drain confirmed continuation without probing")

        var eventDriven = ForegroundInboxPlan()
        eventDriven.started = true
        eventDriven.observe(listening, at: now)
        precondition(eventDriven.nextWake(at: now, busy: false, storageLimited: false) == time(20))
        eventDriven.observe(reconnect, at: time(1))
        precondition(eventDriven.nextWake(at: time(1), busy: false, storageLimited: false) == now + .milliseconds(1100))
        eventDriven.needsPushSnapshot = true
        precondition(eventDriven.nextWake(at: time(1), busy: true, storageLimited: false) == time(2))
        eventDriven.observe(notice, at: time(2))
        eventDriven.observe(listening, at: time(3))
        precondition(eventDriven.liveHintPending, "a busy or cooldown turn must not lose the live hint")
        eventDriven.completed(true, at: time(3))
        precondition(!eventDriven.liveHintPending && !eventDriven.pending)
        let baseline = try JSONDecoder().decode(ForegroundPushSnapshot.self,
            from: Data(#"{"state":"listening","messages_pending":false,"contacts_pending":true,"catch_up_pending":true}"#.utf8))
        var separate = ForegroundInboxPlan()
        separate.contacts.hinted = false
        separate.observe(baseline, at: now)
        precondition(separate.pending && separate.quietCatchUp && !separate.liveHintPending && separate.contacts.hinted)
        separate.completed(true, at: now)
        precondition(!separate.pending && !separate.quietCatchUp)
        separate.contacts.hinted = false
        separate.observe(.init(state: .listening, messagesPending: true, contactsPending: true), at: time(3))
        precondition(separate.pending && separate.liveHintPending && separate.contacts.hinted && !separate.quietCatchUp)
        separate.completed(false, at: time(3))
        precondition(!separate.shouldRefresh(at: time(4), busy: false), "failed reads normally back off")
        let returnTime = Date(timeIntervalSince1970: 123)
        separate.resumeExistingLink(at: returnTime)
        precondition(separate.shouldRefresh(at: time(4), busy: false), "foreground reuse needs immediate catch-up")
        precondition(separate.quietCatchUp && !separate.liveHintPending && separate.liveSince == returnTime)
        precondition(separate.needsPushSnapshot && separate.contacts.hinted && !separate.shouldHeartbeat(at: time(4), busy: false))
        separate.observe(.init(state: .listening, messagesPending: false, contactsPending: true), at: time(4))
        separate.completed(true, at: time(4))
        separate.contacts.hinted = false
        separate.observe(.init(state: .listening, messagesPending: false, contactsPending: true), at: time(7))
        precondition(!separate.pending && !separate.liveHintPending && separate.contacts.hinted,
                     "contact-only notifications never request a message read")
        let opened = Date(timeIntervalSince1970: 1_700_000_000)
        var mixed = ForegroundInboxPlan(catchUpOnReturn: true, foregroundStartedAt: opened)
        mixed.observe(baseline, at: now)
        precondition(mixed.shouldRefresh(at: now, busy: false) && mixed.quietCatchUp)
        precondition(!mixed.liveHintPending && mixed.messageNoticeSince == opened,
                     "a foreground automatic commit may save a fresh row without an explicit message hint")
        mixed.completed(false, at: now)
        mixed.liveSince = opened.addingTimeInterval(7) // Late bridge acknowledgement.
        precondition(mixed.messageNoticeSince == opened)
        mixed.completed(true, at: time(12))
        precondition(!mixed.shouldRefresh(at: time(14), busy: false))
        let reuse = opened.addingTimeInterval(20)
        mixed.resumeExistingLink(at: reuse)
        precondition(mixed.messageNoticeSince == reuse && mixed.quietCatchUp && !mixed.liveHintPending)
        print("Foreground planner checks passed: backup heartbeat, catch-up, real message hints, and contact hints.")
    }

    static func checkForegroundWake() async {
        let wake = ForegroundReceiveWake()
        var signals = wake.events.makeAsyncIterator()
        wake.signalFromRust()
        wake.signal() // A later timer signal must not erase the Rust bit.
        let combined: Void? = await signals.next()
        precondition(combined != nil && wake.takeNativeSignal())
        precondition(!wake.takeNativeSignal())
        wake.finish()
        let afterFinish: Void? = await signals.next()
        precondition(afterFinish == nil, "revocation ends the reception wait")
        print("Foreground wake checks passed: coalescing, timer race and cancellation.")
    }

    static func checkReceiveDiagnostics() async {
        let disk = LiveMemoryDisk()
        let store = DemoStore(liveAccount: "receive_fixture", disk: disk)
        let message = ChatMessage(id: "98", threadID: "fixture_peer", body: "inbound fixture",
                                  outgoing: false, timestamp: 1_700_000_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [message], deferred: [])
        }
        precondition(store.lastReceiveCode == .saved && store.unread(in: "fixture_peer") == 1)
        await store.refreshLive(authorized: { true }) { cursor in
            precondition(cursor == [1])
            return .init(cursor: [1], hasMore: false, messages: [message], deferred: [])
        }
        precondition(store.lastReceiveCode == .replay)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [], deferred: [])
        }
        precondition(store.lastReceiveCode == .empty)
        await store.refreshLive(authorized: { true }) { _ in throw InboxReceiveCode.transport }
        precondition(store.lastReceiveCode == .transport && store.snapshot.cursor == [1])
        let full = (1...256).map { DeferredCommand(kind: Int32($0 + 1_000), payload: [1]) }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [],
                  deferred: full)
        }
        let reopened = DemoStore(liveAccount: "receive_fixture", disk: disk)
        precondition(reopened.snapshot.deferred == full && reopened.snapshot.deferredOverflow == nil)
        let inbound = ChatMessage(id: "99", threadID: "fixture_peer", body: "inbound after capacity",
                                  outgoing: false, timestamp: 1_700_000_001)
        let overflow = DeferredCommand(kind: 4_000, payload: [2, 3])
        // The captured failure: a valid first page and a second page whose
        // deferred command previously rolled back the whole burst forever.
        func fetch(_ cursor: [UInt8]) -> SyncPage {
            if cursor == [2] {
                return .init(cursor: [3], hasMore: true, messages: [inbound], deferred: [])
            }
            precondition(cursor == [3])
            return .init(cursor: [4], hasMore: false, messages: [], deferred: [overflow, overflow])
        }
        disk.failWrites = true
        await reopened.refreshLive(authorized: { true }, fetch: fetch)
        precondition(reopened.lastReceiveCode == .storage && reopened.snapshot.cursor == [2] &&
                     reopened.history("fixture_peer") == [message] && reopened.snapshot.deferredOverflow == nil)
        disk.failWrites = false
        await reopened.refreshLive(authorized: { true }, fetch: fetch)
        precondition(reopened.lastReceiveCode == .saved && reopened.snapshot.cursor == [4])
        precondition(reopened.snapshot.deferred == full && reopened.snapshot.deferredOverflow?.map(\.unpacked) == [overflow])
        let persisted = DemoStore(liveAccount: "receive_fixture", disk: disk)
        precondition(persisted.snapshot.cursor == [4] && persisted.history("fixture_peer") == [message, inbound])
        await persisted.refreshLive(authorized: { true }) { cursor in
            precondition(cursor == [4])
            return .init(cursor: [4], hasMore: false, messages: [inbound], deferred: [overflow])
        }
        precondition(persisted.lastReceiveCode == .replay && persisted.pendingProjectionCount == 257)
        precondition(persisted.unread(in: "fixture_peer") == 2)

        // When deferredOverflow reaches the 8 MiB archive ceiling, retainDeferred
        // must evict oldest non-message (kind != 5) entries first instead of
        // throwing InboxError.overLimit and wedging future syncs.
        var bounded = InboxSnapshot(account: "receive_fixture")
        bounded.deferred = full
        let bigNonMessage = (0..<16).map { index in
            var bytes = [UInt8](repeating: UInt8(index), count: 512 * 1024)
            bytes[0] = UInt8(index & 0xff)
            return DeferredCommand(kind: 9_000 + Int32(index), payload: bytes)
        }
        try bounded.retainDeferred(bigNonMessage)
        precondition((bounded.deferredOverflow?.count ?? 0) == 16)
        let importantMessage = DeferredCommand(kind: 5, payload: [UInt8](repeating: 0xaa, count: 64 * 1024))
        try bounded.retainDeferred([importantMessage])
        precondition(bounded.deferredOverflow?.contains(ArchivedDeferredCommand(importantMessage)) == true)
        precondition((bounded.deferredOverflow?.count ?? 0) == 16)
        precondition(bounded.deferredOverflow?.first?.kind == 9_001)
        try bounded.retainDeferred([DeferredCommand(kind: 9_999, payload: [UInt8](repeating: 0xbb, count: 8 * 1024 * 1024 + 1))])
        try bounded.validate(for: "receive_fixture", sqlite: true)
        print("Full deferred window: incoming page and overflow commit together, recover after a failed write, and do not duplicate.")
    }

    static func checkContactChanges() async throws {
        let disk = LiveMemoryDisk()
        let store = DemoStore(liveAccount: "contact_fixture", disk: disk)
        let message = ChatMessage(id: "31", threadID: "peer", body: "preserved chat",
                                  outgoing: false, timestamp: 1_700_000_000)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [7], hasMore: false, messages: [message], deferred: [])
        }
        let cursor = Data([10, 4, 8, 11, 16, 1])
        let unknown = DeferredContactChange(kind: 912, payload: Data([7]))
        let initial = ContactChangePage(cursor: cursor, more: true, events: [
            .init(kind: .lookup, peer: "peer"), .init(kind: .remove, peer: "peer"),
            .init(kind: .lookup, peer: "other"), .init(kind: .lookup, peer: "peer")
        ], deferred: [unknown])
        let old = store.snapshot
        let oldDisk = disk.bytes
        disk.failWrites = true
        precondition(!store.applyContactChanges(initial, since: old))
        precondition(store.snapshot == old && disk.bytes == oldDisk)
        disk.failWrites = false
        precondition(store.applyContactChanges(initial, since: old))
        precondition(!store.applyContactChanges(initial, since: old))
        precondition(!store.applyContactChanges(initial, since: store.snapshot))
        precondition(store.isContactRemoved("peer") && !store.canMessageIdentity("peer"))
        precondition(store.history("peer") == [message] && store.snapshot.cursor == [7])
        let reopened = DemoStore(liveAccount: "contact_fixture", disk: disk)
        precondition(reopened.snapshot.contactChanges?.pending == ["peer", "other"])
        precondition(reopened.snapshot.contactChanges?.deferred == [unknown])
        let unknownMember = ContactChangeObservation(
            profile: .init(id: "peer", displayName: "Observed"), member: nil, preferences: nil)
        let original = reopened.snapshot
        precondition(!reopened.applyContactChangeObservation(unknownMember, peer: "other", since: original))
        precondition(reopened.applyContactChangeObservation(unknownMember, peer: "peer", since: original))
        precondition(!reopened.canMessageIdentity("peer") && reopened.isContactRemoved("peer"))
        precondition(reopened.history("peer") == [message])

        let refresh = ContactChangePage(cursor: Data([10, 4, 8, 11, 16, 2]), more: false,
                                        events: [.init(kind: .lookup, peer: "peer")], deferred: [unknown])
        precondition(reopened.applyContactChanges(refresh, since: reopened.snapshot))
        let exact = ContactChangeObservation(
            profile: .init(id: "peer", displayName: "Confirmed"), member: true, preferences: nil)
        precondition(reopened.applyContactChangeObservation(exact, peer: "peer", since: reopened.snapshot))
        precondition(reopened.canMessageIdentity("peer") && !reopened.isContactRemoved("peer"))
        precondition(reopened.directoryMatches("Confirmed").map(\.id) == ["peer"])
        precondition(reopened.snapshot.contactChanges?.deferred == [unknown])

        let moment = ContinuousClock.now
        var plan = ForegroundContactPlan()
        precondition(plan.work(.init(), hasMessageCursor: false, at: moment) == nil)
        let pending = ContactChangeCheckpoint(cursor: cursor, more: true, pending: ["peer", "other"])
        precondition(plan.work(pending, hasMessageCursor: true, at: moment) == .page)
        plan.completed(.page, committed: true, at: moment)
        precondition(plan.work(pending, hasMessageCursor: true, at: moment) == .lookup("other"))
        plan.completed(.lookup("other"), committed: false, at: moment)
        let later = moment.advanced(by: .seconds(6))
        precondition(plan.work(pending, hasMessageCursor: true, at: later) == .page)
        precondition(plan.work(pending, hasMessageCursor: true, at: later) == .lookup("peer"))
        print("Contact change checks passed: independent cursor, ordered removal, durable lookup, membership proof and retry fairness.")
    }

    static func checkLogoutJournal() async throws {
        let disk = LiveMemoryDisk()
        let account = "logout_test"
        let journal = AccountLogoutJournal(account: account, disk: disk)
        let id = UUID()
        disk.failWrites = true
        do {
            _ = try journal.begin(operation: id)
            preconditionFailure("logout must not submit with an unwritten fence")
        } catch {}
        precondition(disk.bytes == nil)
        disk.failWrites = false
        let intent = try journal.begin(operation: id)
        precondition(intent.outcome == .submitting)

        // Relaunch sees inhibition, never an operation that can be replayed.
        let reopened = NativeWorkspace(profile: Data(#"{"account":"logout_test"}"#.utf8),
                                       installation: UUID(), logoutDisk: disk)!
        await reopened.readRememberedLogin()
        await reopened.resume()
        precondition(!reopened.savedOnDevice && reopened.phase == .idle && reopened.logoutRecord == intent)
        await reopened.logout(confirmedAccount: "other", selection: UUID())
        let original = try journal.load()
        precondition(original == intent)

        let malformed = AccountLogoutReceipt(account: account, operation: id, outcome: .confirmed,
                                             credentialsCleared: true, serviceCode: -7)
        let unknown = try journal.settle(intent, reply: malformed)
        precondition(unknown?.outcome == .unknown)
        let cleaned = try journal.markCredentialsCleared(for: unknown!)
        precondition(cleaned?.credentialsCleared == true && cleaned?.outcome == .unknown)
        let second = try journal.begin()
        let obsolete = try journal.settle(intent, reply: nil)
        precondition(obsolete == nil)
        let confirmed = try journal.settle(second,
            reply: .init(account: account, operation: second.operation, outcome: .confirmed,
                         credentialsCleared: true, serviceCode: 0))
        precondition(confirmed?.outcome == .confirmed)

        let other = AccountLogoutJournal(account: "foreign", disk: disk)
        do {
            _ = try other.load()
            preconditionFailure("logout must not accept another account's record")
        } catch {}
        let removed = try journal.allowNewRecord(after: confirmed!)
        let final = try journal.load()
        precondition(removed && final == nil)
        print("Logout journal checks passed: durable fence, no replay, foreign/stale receipts and verified confirmation.")
    }
}
