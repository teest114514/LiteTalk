import Foundation

private final class SummaryDisk: InboxPersistence {
    var data: Data?
    var reject = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@main
@MainActor
private enum LocalScheduledSummaryChecks {
    static func main() async throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let account = "summary_fixture"
        let inboxDisk = SummaryDisk()
        let store = DemoStore(liveAccount: account, disk: inboxDisk)
        let thread = "selected_peer"
        let main = row("800", thread, time.addingTimeInterval(-30), "selected evidence")
        let earlier = row("801", thread, time.addingTimeInterval(-7_201), "outside time window")
        let outside = row("800", "outside_peer", time.addingTimeInterval(-20), "outside scope")
        let tooNew = row("802", thread, time, "exclusive upper boundary")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [main, earlier, outside, tooNew], deferred: [])
        }
        let savedScope = inboxDisk.data
        let journalDisk = SummaryDisk()
        let board = try LocalScheduledSummary(account: account, disk: journalDisk)
        let rule = LocalSummaryRule(id: UUID(), revision: UUID(), title: "Fixture summary",
                                    sources: [thread], focus: "Focus on decisions", enabled: true,
                                    frequency: .interval, timeZoneID: "Asia/Singapore", hour: 18, minute: 0,
                                    weekday: 2, intervalHours: 2, window: .cycle, windowHours: 24,
                                    customStart: nil, customEnd: nil, nextAt: time)
        precondition(rule.valid && rule.next(after: time) == time.addingTimeInterval(7_200))
        precondition(rule.interval(endingAt: time)?.start == time.addingTimeInterval(-7_200))
        precondition(board.save(rule, store: store))
        var calls = 0
        var permission = true
        let closure: (String) async throws -> String = { prompt in
            calls += 1
            precondition(prompt.contains("selected evidence") && prompt.contains("Focus on decisions"))
            precondition(!prompt.contains("outside") && !prompt.contains("exclusive upper boundary"))
            precondition(!prompt.contains(thread))
            precondition(board.jobs.first?.phase == .running && board.rules.first?.nextAt == time.addingTimeInterval(7_200))
            let attempt = await board.run(rule.id, store: store, permitted: { true }, generate: { _ in "wrong" }, now: time)
            precondition(!attempt)
            return "Reviewed fixture."
        }
        journalDisk.reject = true
        await board.runDue(store: store, permitted: { permission }, generate: closure, now: time)
        precondition(calls == 0 && board.jobs.isEmpty && board.rules.first?.nextAt == time)
        journalDisk.reject = false
        await board.runDue(store: store, permitted: { permission }, generate: closure, now: time)
        precondition(calls == 1 && inboxDisk.data == savedScope)
        let first = board.jobs.first!
        precondition(first.phase == .ready && first.keys == [main.key] && board.permits(first, store: store))
        precondition(first.deliveryPlan == nil)
        let reopened = try LocalScheduledSummary(account: account, disk: journalDisk)
        await reopened.runDue(store: store, permitted: { permission }, generate: closure, now: time)
        precondition(calls == 1 && reopened.jobs.count == 1)
        precondition((try? LocalScheduledSummary(account: "other_fixture", disk: journalDisk)) == nil)

        let draft = ShortcutDraftInbox()
        let id = try draft.stage(first.text!, recipient: nil, account: account, unlocked: true, origin: .summary) {
            board.permits(first, store: store)
        }
        precondition(draft.review(id, account: account, recipient: "outside_peer", text: first.text!) != nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [main.key])
        }
        precondition(!board.permits(first, store: store))
        precondition(draft.review(id, account: account, recipient: "outside_peer", text: first.text!) == nil)

        let late = await board.run(rule.id, store: store, permitted: { permission }, generate: { _ in
            permission = false
            return "must not be saved by a revoked writer"
        }, now: time.addingTimeInterval(1))
        precondition(!late)
        let protected = try LocalScheduledSummary(account: account, disk: journalDisk)
        precondition(protected.jobs.first?.phase == .running && protected.jobs.first?.text == nil)
        precondition(protected.rules.first?.nextAt == time.addingTimeInterval(7_200))
        try await checkAutomaticDelivery(now: time)
        try await checkModelSelection(now: time)
        print("Scheduled summary checks passed: exact filtered deletion, account scope, durable delivery, and revocation.")
    }

    private static func checkModelSelection(now: Date) async throws {
        let endpoint = "https://model.example/v1/chat/completions"
        let revision = UUID()
        let config = SummaryModelConfiguration(revision: revision, endpoint: endpoint, model: "fixture/model", key: "fixture-secret")
        precondition(config.permits(revision: revision, approved: [endpoint]))
        precondition(!config.permits(revision: UUID(), approved: [endpoint]))
        precondition(!config.permits(revision: revision, approved: ["https://model.example/other/chat/completions"]))
        precondition(!SummaryModelConfiguration.validEndpoint("https://user@model.example/v1/chat/completions"))
        precondition(!SummaryModelConfiguration.validEndpoint("http://model.example/v1/chat/completions"))
        let account = "model_fixture"
        let source = "known_source"
        let disk = SummaryDisk()
        let store = DemoStore(liveAccount: account, disk: SummaryDisk())
        let board = try LocalScheduledSummary(account: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false,
                  messages: [row("990", source, now.addingTimeInterval(-60), "Fixture excerpt")], deferred: [])
        }
        func create(_ seconds: TimeInterval) -> LocalSummaryRule {
            .init(id: UUID(), revision: UUID(), title: "Model test", sources: [source], focus: "",
                  enabled: true, frequency: .interval, timeZoneID: "Asia/Singapore", hour: 12, minute: 0,
                  weekday: 1, intervalHours: 1, window: .cycle, windowHours: 1,
                  customStart: nil, customEnd: nil, nextAt: now.addingTimeInterval(seconds))
        }
        var external = create(-30)
        external.externalModelRevision = revision
        let local = create(-15)
        precondition(board.save(external, store: store) && board.save(local, store: store))
        let available = board.dueRule(store: store, now: now, ready: { $0.externalModelRevision == nil })
        precondition(available?.id == local.id)
        let generated = await board.runDue(ruleID: local.id, store: store, permitted: { true },
                                           generate: { input in
            precondition(input.contains("Fixture excerpt") && !input.contains("fixture-secret"))
            return "Fixture response."
        }, now: now)
        precondition(generated?.ruleID == local.id && generated?.externalModelRevision == nil)
        precondition(board.rules.first(where: { $0.id == external.id })?.nextAt == external.nextAt)
        let persisted = try LocalScheduledSummary(account: account, disk: disk)
        precondition(persisted.rules.first?.externalModelRevision == revision)
        precondition(!String(decoding: disk.data!, as: UTF8.self).contains(config.key))
    }

    private static func checkAutomaticDelivery(now: Date) async throws {
        let account = "delivery_fixture"
        let source = "source_peer"
        let targets = ["target_a", "target_b", "target_c"]
        let inbox = SummaryDisk()
        let disk = SummaryDisk()
        let store = DemoStore(liveAccount: account, disk: inbox)
        let board = try LocalScheduledSummary(account: account, disk: disk)
        let evidence = row("900", source, now.addingTimeInterval(-30), "Scoped text")
        let context = targets.enumerated().map { offset, target in
            row(String(910 + offset), target, now.addingTimeInterval(-20), "Unselected")
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [evidence] + context, deferred: [])
        }
        let ruleID = UUID()
        func rule(due: Date, id: UUID? = nil) -> LocalSummaryRule {
            var rule = LocalSummaryRule(id: id ?? ruleID, revision: UUID(), title: "Fixture delivery",
                                        sources: [source], focus: "", enabled: true, frequency: .interval,
                                        timeZoneID: "Asia/Singapore", hour: 18, minute: 0, weekday: 2,
                                        intervalHours: 2, window: .cycle, windowHours: 2,
                                        customStart: nil, customEnd: nil, nextAt: due)
            rule.autoRecipients = targets
            return rule
        }
        var invalid = rule(due: now)
        invalid.autoRecipients = ["target_a", "TARGET_A"]
        precondition(!board.save(invalid, store: store))
        precondition(board.save(rule(due: now), store: store))
        let generate: (String) async throws -> String = { prompt in
            precondition(prompt.contains("Scoped text") && !prompt.contains("Unselected"))
            return "Reviewed fixture."
        }
        let preview = await board.run(ruleID, store: store, permitted: { true }, generate: generate, now: now)
        precondition(preview && board.jobs.first?.deliveryPlan == nil)
        let firstPreview = board.jobs.first!
        let all = LocalScheduledSummary.HistoryDeletionScope.matching(query: "", rule: nil, status: nil)
        let identity: (String) -> String = { $0 }
        let beforeDelivery = board.reviewHistoryDeletion(all, store: store, title: identity)!
        let never: (TextSubmission, () -> Bool) async -> TextSubmissionOutcome = { _, _ in
            preconditionFailure("manual, reopened, or already dispatched job reached the driver")
        }
        await board.deliver(board.jobs.first!, store: store, permitted: { true }, send: never, clock: { now })

        let pending = await board.runDue(store: store, permitted: { true }, generate: generate, now: now)
        guard let job = pending, job.deliveryPlan?.recipients == targets else {
            preconditionFailure("scheduled job did not bind confirmed recipients")
        }
        let reopened = try LocalScheduledSummary(account: account, disk: disk)
        await reopened.deliver(job, store: store, permitted: { true }, send: never, clock: { now })
        var attempts: [String] = []
        await board.deliver(job, store: store, permitted: { true }, send: { intent, authorized in
            precondition(board.deleteHistory(beforeDelivery, store: store, title: identity) == .busy)
            let target = intent.confirmedRecipient
            precondition(authorized() && intent.body == "[小而美定时摘要]\nReviewed fixture.")
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: inbox.data!)
            precondition(saved.messages.contains {
                $0.threadID == target && $0.delivery == intent.delivery && $0.delivery?.scheduledSummary == job.id &&
                    $0.delivery?.phase == .submitting
            })
            attempts.append(target)
            return target == targets[0] ? .accepted("999") : .needsReview
        }, clock: { now })
        precondition(attempts == Array(targets.prefix(2)))
        precondition(store.scheduledSummaryReceipt(job.id, to: targets[0]) == .accepted)
        precondition(store.scheduledSummaryReceipt(job.id, to: targets[1]) == .needsReview)
        precondition(store.scheduledSummaryReceipt(job.id, to: targets[2]) == nil)
        await board.deliver(job, store: store, permitted: { true }, send: never, clock: { now })

        let later = now.addingTimeInterval(120)
        precondition(board.historyStatus(job, store: store) == .attention)
        let alias: (String) -> String = { $0 == "target_c" ? "Recipient Alias" : $0 }
        precondition(board.history(query: "recipient alias", rule: ruleID, status: .attention,
                                   store: store, title: alias).map(\.id) == [job.id])
        precondition(board.history(query: "reviewed", rule: ruleID, status: .preview, store: store,
                                   title: alias).count == 1)
        precondition(board.prepareManual(job.id, recipients: ["not_known"], store: store, now: later) == nil)
        precondition(board.deleteRule(ruleID))
        let initialSelection = board.prepareManual(job.id, recipients: [targets[2], targets[0]], store: store, now: later)!
        let stale = await reopened.deliverManually(initialSelection, store: store, permitted: { true }, send: never, clock: { later })
        precondition(!stale)
        let replayedAfterExpiry = await board.deliverManually(initialSelection, store: store, permitted: { true },
                                                               send: never, clock: { later.addingTimeInterval(121) })
        precondition(!replayedAfterExpiry)
        let unsaved = board.prepareManual(job.id, recipients: [targets[0]], store: store, now: later)!
        disk.reject = true
        let unsavedResult = await board.deliverManually(unsaved, store: store, permitted: { true }, send: never, clock: { later })
        precondition(!unsavedResult && board.jobs.first?.manualBatches == nil)
        disk.reject = false
        let approved = board.prepareManual(job.id, recipients: [targets[2], targets[0]], store: store, now: later)!
        var manualAttempts: [String] = []
        let manual = await board.deliverManually(approved, store: store, permitted: { true }, send: { intent, stillAllowed in
            precondition(intent.delivery.manualSummaryBatch == approved.id && intent.body == approved.body)
            let restored = try! LocalScheduledSummary(account: account, disk: disk)
            precondition(restored.jobs.first?.manualBatches?.first == approved.batch)
            precondition(stillAllowed() && board.sendingID == job.id)
            manualAttempts.append(intent.confirmedRecipient)
            return .accepted(String(950 + manualAttempts.count))
        }, clock: { later })
        precondition(manual && manualAttempts == [targets[0], targets[2]])
        precondition(board.historyStatus(board.jobs.first!, store: store) == .submitted)
        precondition(store.scheduledSummaryReceipt(job.id, batch: approved.id, to: targets[0]) == .accepted)
        precondition(store.scheduledSummaryReceipt(job.id, to: targets[1]) == .needsReview)
        let replay = await board.deliverManually(approved, store: store, permitted: { true }, send: never, clock: { later })
        precondition(!replay)

        precondition(board.save(rule(due: later), store: store))
        precondition(board.deleteHistory(beforeDelivery, store: store, title: identity) == .changed)
        let filter = LocalScheduledSummary.HistoryDeletionScope.matching(query: "reviewed", rule: ruleID, status: .preview)
        let unmatched = LocalScheduledSummary.HistoryDeletionScope.matching(query: "not present", rule: ruleID, status: .preview)
        precondition(all.isUnfiltered && !filter.isUnfiltered &&
                     board.reviewHistoryDeletion(unmatched, store: store, title: identity) == nil)
        let staleFilter = board.reviewHistoryDeletion(filter, store: store, title: identity)!
        precondition(staleFilter.count == 1)
        let otherRule = UUID()
        precondition(board.save(rule(due: later, id: otherRule), store: store))
        let otherGenerated = await board.run(otherRule, store: store, permitted: { true }, generate: generate, now: later)
        precondition(otherGenerated)
        let otherPreview = board.jobs.first!
        let otherText = await board.run(ruleID, store: store, permitted: { true }, generate: { _ in "Keep this alternative" }, now: later)
        precondition(otherText)
        let excludedBySearch = board.jobs.first!
        precondition(board.reviewHistoryDeletion(filter, store: store, title: identity) == staleFilter)
        let newPreview = await board.run(ruleID, store: store, permitted: { true }, generate: generate, now: later)
        precondition(newPreview)
        precondition(board.deleteHistory(staleFilter, store: store, title: identity) == .changed)
        let exact = board.reviewHistoryDeletion(filter, store: store, title: identity)!
        precondition(exact.count == 2)
        let pendingRemoved = board.prepareManual(firstPreview.id, recipients: [targets[0]], store: store, now: later)!
        let wrongStore = DemoStore(liveAccount: "not_this_account", disk: SummaryDisk())
        precondition(board.deleteHistory(exact, store: wrongStore, title: identity) == .changed)
        let diskBefore = disk.data
        let inboxBefore = inbox.data
        disk.reject = true
        precondition(board.deleteHistory(exact, store: store, title: identity) == .storageUnavailable &&
                     disk.data == diskBefore && board.reviewHistoryDeletion(filter, store: store, title: identity) == exact)
        disk.reject = false
        precondition(board.deleteHistory(exact, store: store, title: identity) == .deleted && inbox.data == inboxBefore)
        precondition(board.jobs.map(\.id) == [excludedBySearch.id, otherPreview.id, job.id])
        precondition(board.rules.count == 2)
        let deletedDraft = await board.deliverManually(pendingRemoved, store: store, permitted: { true }, send: never, clock: { later })
        precondition(!deletedDraft)
        let keptOnDisk = try LocalScheduledSummary(account: account, disk: disk)
        precondition(keptOnDisk.jobs == board.jobs)
        let one = board.reviewHistoryDeletion(.single(excludedBySearch.id), store: store, title: identity)!
        precondition(one.count == 1 && board.deleteHistory(one, store: store, title: identity) == .deleted)
        let unrelatedDraft = board.prepareManual(otherPreview.id, recipients: [targets[0]], store: store, now: later)!
        let single = board.reviewHistoryDeletion(.single(job.id), store: store, title: identity)!
        precondition(board.deleteHistory(single, store: store, title: identity) == .deleted)
        var stillAuthorized = false
        let keptDraft = await board.deliverManually(unrelatedDraft, store: store, permitted: { true }, send: { intent, authorized in
            stillAuthorized = authorized() && intent.confirmedRecipient == targets[0]
            return .accepted("955")
        }, clock: { later })
        precondition(keptDraft && stillAuthorized)

        let next = await board.runDue(ruleID: ruleID, store: store, permitted: { true }, generate: generate, now: later)!
        await board.deliver(next, store: store, permitted: { true }, send: { intent, authorized in
            precondition(intent.confirmedRecipient == targets[0] && authorized())
            await store.refreshLive(authorized: { true }) { _ in
                .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [evidence.key])
            }
            precondition(!authorized())
            return .notSubmitted
        }, clock: { later })
        precondition(store.scheduledSummaryReceipt(next.id, to: targets[0]) == .notSubmitted)
        precondition(store.scheduledSummaryReceipt(next.id, to: targets[1]) == nil)
        precondition(board.history(query: "reviewed", rule: nil, status: nil, store: store, title: alias).isEmpty)
        let outboxData = inbox.data
        let clear = board.reviewHistoryDeletion(all, store: store, title: identity)!
        precondition(clear.count == 2)
        disk.reject = true
        precondition(board.deleteHistory(clear, store: store, title: identity) == .storageUnavailable && !board.jobs.isEmpty)
        disk.reject = false
        precondition(board.deleteHistory(clear, store: store, title: identity) == .deleted && board.jobs.isEmpty && board.rules.count == 2)
        precondition(inbox.data == outboxData && store.scheduledSummaryReceipt(job.id, batch: approved.id, to: targets[0]) == .accepted)
    }

    private static func row(_ id: String, _ thread: String, _ time: Date, _ body: String) -> ChatMessage {
        .init(id: id, threadID: thread, body: body, outgoing: false, timestamp: time.timeIntervalSince1970)
    }
}
