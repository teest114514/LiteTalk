import ChatCore
import WeChatTransport
import CoreGraphics
import Foundation
import Network
#if os(iOS)
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UserNotifications
#endif

extension NativeWorkspace {
    func noteMediaCatchUpBoundary() {
        guard inbox != nil, !account.isEmpty else { return }
        if mediaCatchUpFrom?.account != account { mediaCatchUpFrom = (account, .now) }
    }

    func startForegroundReception(catchUpOnReturn: Bool = false) {
        #if os(iOS)
        guard parkedSessionLease == nil else { return }
        #endif
        guard appInForeground, phase == .connected, receptionTask == nil, let owner = link,
              !isPhoneDirectSetup || directNetworkAvailable != false else { return }
        let generation = owner.setPushForeground(true)
        guard generation != 0 else { return }
        let request = lease
        receptionGeneration = generation
        #if os(iOS)
        if isPhoneDirectSetup, directPathMonitor != nil {
            owner.setPushNetworkPath(directNetworkAvailable, generation: generation)
        }
        #endif
        receptionState = .starting
        let wake = ForegroundReceiveWake()
        let subscribed = owner.setPushWake(wake, generation: generation, enabled: true)
        receptionWake = wake
        #if os(iOS)
        avatarEpoch = UUID()
        #endif
        let noticeWindowStart = foregroundStartedAt ?? .now
        receptionTask = Task { [weak self, owner, wake] in
            defer {
                if subscribed { _ = owner.setPushWake(wake, generation: generation, enabled: false) }
                wake.finish()
            }
            let plan = ForegroundInboxPlan(catchUpOnReturn: catchUpOnReturn, foregroundStartedAt: noticeWindowStart)
            await WorkspaceReceiveLoop.run(wake: wake, registered: subscribed, starting: plan) { [weak self] signal, plan in
                guard let self else { return .stop }
                let epoch = self.receptionSceneEpoch
                let keepGoing = await self.receivePass(owner, request: request, generation: generation,
                                                       sceneEpoch: epoch, nativeSignal: signal, plan: &plan)
                if self.receptionSceneEpoch != epoch, self.receptionGeneration == generation,
                   self.current(owner, request) { return .continueImmediately }
                guard keepGoing || (self.passivePhoneReceive && self.current(owner, request)) else { return .stop }
                return .wait(until: self.nextReceptionWake(plan))
            }
        }
    }

    private func nextReceptionWake(_ plan: ForegroundInboxPlan) -> ContinuousClock.Instant? {
        if passivePhoneReceive {
            #if os(iOS)
            if inbox?.moreMessagesPending == true && canAccessPairingData && !lockedBackgroundHintOnly {
                return ContinuousClock.now + .seconds(1)
            }
            #endif
            return nil
        }
        let now = ContinuousClock.now
        if isPhoneDirectSetup, directNetworkAvailable == false { return now + .seconds(20) }
        return plan.nextWake(at: now, busy: syncing || activeScopedSends != 0, storageLimited: inbox?.status == .storageLimit)
    }

    func stopForegroundReception(preservingCall: Bool = false) {
        passivePhoneReceive = false
        backgroundReceiveSince = nil
        catchUpOnReusedLinkAt = nil
        foregroundNoticeDrain = .init()
        #if os(iOS)
        backgroundAudioKeepAlive.stop()
        lockedBackgroundHintOnly = false
        pendingUnlockSync = false
        lastLockedHintNoticeAt = nil
        #endif
        if !preservingCall { _ = link?.setPushForeground(false) }
        inbox?.clearNotificationReaders()
        dismissForegroundChatNotice()
        #if os(iOS)
        stopForegroundRinging()
        channelsCoverCache = .init(limit: 24)
        channelsCoverBudget = 24
        if !preservingCall {
            pictureInPictureReturn?.cancel()
            pictureInPictureReturn = nil
            backgroundPictureInPictureCallID = nil
            voiceAudio.stop()
            stopCallVideo()
            voiceTask?.cancel()
            voiceTask = nil
            voiceDisplay = nil
        }
        #endif
        callNoticeExpiry?.cancel()
        callNoticeExpiry = nil
        callNotices = .init()
        decliningCall = nil
        callActionNotice = nil
        receptionTask?.cancel()
        receptionTask = nil
        receptionWake?.finish()
        receptionWake = nil
        if !preservingCall { receptionGeneration = 0 }
        receptionState = nil
        updatingContactChanges = false
        updatingDirectoryNames = false
        updatingConversationMetadata = false
    }

    func receiving(_ owner: NativeLink, _ request: UUID, _ generation: UInt64) -> Bool {
        current(owner, request) && appInForeground && phase == .connected &&
            receptionGeneration == generation && !Task.isCancelled
    }

    private func passivelyReceiving(_ owner: NativeLink, _ request: UUID, _ generation: UInt64) -> Bool {
        passivePhoneReceive && !appInForeground && backgroundReceiveSince != nil && canAccessPairingData &&
            !lockedBackgroundHintOnly &&
            current(owner, request) && phase == .connected && receptionGeneration == generation && !Task.isCancelled
    }
    private func receivePass(
        _ owner: NativeLink, request: UUID, generation: UInt64, sceneEpoch: UUID,
        nativeSignal: Bool, plan: inout ForegroundInboxPlan
    ) async -> Bool {
        if passivePhoneReceive, current(owner, request), receptionGeneration == generation {
            #if os(iOS)
            if lockedBackgroundHintOnly || !canAccessPairingData {
                if let event = owner.takePushEvents(generation: generation), event.messagesPending {
                    pendingUnlockSync = true
                    deliverLockedBackgroundHintNotice()
                }
                return true
            }
            #endif
            // During the inactive transition leave Rust hints untouched. The
            // actual background event supplies the timestamp and wakes us.
            guard let since = backgroundReceiveSince, passivelyReceiving(owner, request, generation),
                  let inbox, !syncing, activeScopedSends == 0 else { return true }
            let event = owner.takePushEvents(generation: generation)
            let hasPending = (event?.state == .listening && event?.messagesPending == true) || pendingUnlockSync
            if hasPending, inbox.status != .storageLimit {
                pendingUnlockSync = false
                _ = await performRefresh(foreground: generation, messageNoticeSince: since, passive: true)
            }
            if event?.momentsPending == true, passivelyReceiving(owner, request, generation) {
                await syncMomentsInteractionsInBackground(notify: true)
            }
            return true
        }
        func mayContinue() -> Bool {
            sceneEpoch == receptionSceneEpoch && receiving(owner, request, generation)
        }
        guard mayContinue(), let inbox else { return false }
        if let resumedAt = catchUpOnReusedLinkAt {
            catchUpOnReusedLinkAt = nil
            plan.resumeExistingLink(at: resumedAt)
            momentsSyncHinted = true
        }
        if nativeSignal { plan.needsPushSnapshot = true }
        if isPhoneDirectSetup, directNetworkAvailable == false { return true }
        let now = ContinuousClock.now
        if let at = plan.maintenanceAt, now >= at { plan.maintenanceAt = nil }
        if let at = plan.unregisteredCheckAt, now >= at {
            plan.needsPushSnapshot = true
            plan.unregisteredCheckAt = now + .seconds(10)
        }
        var current = ForegroundPushSnapshot(state: receptionState ?? .starting, messagesPending: false)
        // Leave user actions first in the queue; a hint remains sticky in
        // Rust/Swift until this pass can consume it.
        let busy = syncing || activeScopedSends != 0
        if !busy, !plan.started, plan.nextStart.map({ now >= $0 }) ?? true {
            let reply = try? await owner.receive(.init(.start, generation: generation, cursor: inbox.snapshot.cursor))
            guard mayContinue() else { return false }
            if reply?.kind == "push_started" {
                plan.started = true
                plan.liveSince = .now
                plan.needsPushSnapshot = true
            } else {
                if reply?.error == "approval_required" || reply?.error == "account_mismatch" {
                    endRejectedConnection(reply?.error)
                    return false
                }
                if reply?.error != "busy" {
                    current = .init(state: .reconnecting, messagesPending: false)
                }
                plan.nextStart = now.advanced(by: .seconds(reply?.error == "busy" ? 1 : 12))
            }
        }
        if plan.started, plan.needsPushSnapshot,
           plan.snapshotRetryAt.map({ now >= $0 }) ?? true {
            if let snapshot = owner.takePushEvents(generation: generation) {
                current = snapshot
                plan.needsPushSnapshot = false
                plan.snapshotRetryAt = nil
            } else {
                plan.snapshotRetryAt = now + .seconds(10)
                current = .init(state: .reconnecting, messagesPending: false)
            }
        }
        receptionState = current.state
        if current.momentsPending == true { momentsSyncHinted = true }
        plan.observe(current, backlog: inbox.moreMessagesPending, hasCursor: !inbox.snapshot.cursor.isEmpty, at: .now)
        if inbox.status != .storageLimit, plan.shouldHeartbeat(at: .now, busy: syncing || activeScopedSends != 0) {
            let reply = try? await owner.receive(.init(.heartbeat, generation: generation, cursor: inbox.snapshot.cursor))
            guard mayContinue(), self.inbox === inbox else { return false }
            if reply?.error == "approval_required" || reply?.error == "account_mismatch" {
                endRejectedConnection(reply?.error)
                return false
            }
            let result: ForegroundInboxPlan.HeartbeatResult
            if reply?.kind == "heartbeat", let heartbeat = reply?.heartbeat {
                directSyncUnreachable = false
                #if os(iOS)
                directRenewedAfterSessionRejection = false
                #endif
                if heartbeat.momentsPending == true { momentsSyncHinted = true }
                result = .received(heartbeat)
            } else if reply?.kind == "heartbeat_not_needed" {
                result = .notNeeded
            } else if reply?.error == "busy" {
                result = .busy
            } else {
                if reply?.error == "transport_unavailable" { directSyncUnreachable = isPhoneDirectSetup }
                result = .failed
            }
            plan.completeHeartbeat(result, at: .now)
        }
        if inbox.status != .storageLimit, plan.shouldRefresh(at: ContinuousClock.now, busy: syncing || activeScopedSends != 0) {
            let success = await performRefresh(foreground: generation, messageNoticeSince: plan.messageNoticeSince, quietCatchUp: plan.quietCatchUp)
            guard mayContinue() else { return false }
            plan.completed(success, backlog: inbox.moreMessagesPending, at: ContinuousClock.now)
        }
        if plan.directoryNameRound != directoryNameRound {
            plan.directoryNameRound = directoryNameRound
            plan.directoryNames = .init()
        }
        let nameTime = ContinuousClock.now
        if plan.directoryNames.due(at: nameTime), readyForDirectoryNames(inbox, waitForAvatar: false),
           mayContinue() {
            let excluded = plan.directoryNames.excluded(at: nameTime)
            let peers = inbox.pendingDirectoryNames(excluding: excluded, prioritizing: displayedNamePeers,
                                                    singleOnly: plan.directoryNames.singleOnly)
            let received = peers.isEmpty ? [] : await fetchDirectoryNames(
                peers, owner: owner, inbox: inbox, request: request, generation: generation
            )
            guard mayContinue() else { return false }
            plan.directoryNames.completed(peers, received: received, at: .now)
            if !peers.isEmpty { plan.scheduleMaintenance(at: .now + .seconds(1)) }
        }
        if directoryInventory.due(at: .now, cache: inbox.snapshot.directory), readyForDirectoryNames(inbox),
           mayContinue() {
            // One page per automatic pass keeps message sync and user
            // actions ahead of a large address book.
            await syncDirectory(owner, inbox: inbox, request: request, generation: generation, pageLimit: 1)
            guard mayContinue() else { return false }
            if inbox.directoryStatus == .partial { plan.scheduleMaintenance(at: .now + .seconds(3)) }
        }
        if !syncing, activeScopedSends == 0, inbox.directoryStatus != .loading,
           let work = plan.contacts.work(inbox.snapshot.contactChanges ?? .init(),
                                         hasMessageCursor: !inbox.snapshot.cursor.isEmpty,
                                         at: ContinuousClock.now) {
            let success = await updateContactChanges(work, owner: owner, inbox: inbox,
                                                     request: request, generation: generation)
            guard mayContinue() else { return false }
            plan.contacts.completed(work, committed: success, at: ContinuousClock.now)
            let checkpoint = inbox.snapshot.contactChanges
            if checkpoint?.more == true || checkpoint?.pending.isEmpty == false {
                plan.scheduleMaintenance(at: .now + .seconds(success ? 2 : 5))
            }
        } else if !plan.pending, readyForDirectoryNames(inbox), mayContinue() {
            let requirements = (inbox.snapshot.directory?.rosterRefreshVersions ?? [:]).filter {
                inbox.canReadLocalThread($0.key)
            }
            if let room = plan.groupRosters.take(requirements, at: .now) {
                _ = await refreshRoster(room, foreground: generation)
                plan.scheduleMaintenance(at: .now + .seconds(3))
                return mayContinue()
            }
            let details = (inbox.snapshot.directory?.announcementRefreshVersions ?? [:]).filter {
                inbox.canReadLocalThread($0.key) && inbox.snapshot.directory?.rosters[$0.key] != nil &&
                    inbox.snapshot.directory?.rosterRefreshVersions?[$0.key] == nil
            }
            if let room = plan.groupDetails.take(details, at: .now) {
                await refreshGroupAnnouncement(room, owner: owner, inbox: inbox, lease: request, generation: generation)
                plan.scheduleMaintenance(at: .now + .seconds(3))
                return mayContinue()
            }
            if ownNickname == nil, plan.nicknameAttempts < 3 {
                await fetchOwnNickname(owner, inbox: inbox, request: request, generation: generation, plan: &plan)
                if plan.nicknameAttempts < 3 { plan.scheduleMaintenance(at: .now + .seconds(1)) }
                return mayContinue()
            }
        }
        if plan.stickerRevision != inbox.snapshot.stickerRefreshRevision {
            plan.stickerRevision = inbox.snapshot.stickerRefreshRevision
            plan.stickerRefreshNeeded = true
            plan.stickerRefreshFailures = 0
        }
        if plan.stickerRefreshNeeded, plan.stickerRefreshFailures < 3,
           !plan.pending, !syncing, activeScopedSends == 0, !libraryMutationRunning,
           mayContinue() {
            if let next = plan.nextStickerRefresh, next > .now {
                plan.scheduleMaintenance(at: next)
            } else {
                let success = await reconcileStickerLibrary(owner, inbox: inbox, request: request, generation: generation)
                guard mayContinue() else { return false }
                plan.stickerRefreshNeeded = !success
                plan.stickerRefreshFailures = success ? 0 : plan.stickerRefreshFailures + 1
                plan.nextStickerRefresh = .now + .seconds(success ? 15 : 10 * plan.stickerRefreshFailures)
                if !success { plan.scheduleMaintenance(at: plan.nextStickerRefresh!) }
            }
        }
        if !plan.pending, !syncing, activeScopedSends == 0,
           mayContinue(),
           plan.nextExpansion.map({ $0 <= ContinuousClock.now }) ?? true {
            let now = ContinuousClock.now
            let pending = inbox.pendingCardRows().reversed().lazy.filter {
                $0.pendingCardPacket != nil && !inbox.isRecalled($0.serviceKey) &&
                inbox.canReadLocalThread($0.threadID)
            }
            let candidate = pending.first { row in
                let record = plan.expansions[row.key]
                return (record?.attempts ?? 0) < 3 && (record?.retry ?? now) <= now
            }
            if let candidate, plan.expansions[candidate.key] != nil || plan.expansions.count < 128 {
                let attempts = (plan.expansions[candidate.key]?.attempts ?? 0) + 1
                let completed = await expandCard(candidate, owner: owner, inbox: inbox, request: request, generation: generation)
                guard mayContinue() else { return false }
                let next = ContinuousClock.now
                if completed { plan.expansions.removeValue(forKey: candidate.key) }
                else { plan.expansions[candidate.key] = (attempts, next + .seconds(15 * attempts)) }
                plan.nextExpansion = next + .seconds(8)
                plan.scheduleMaintenance(at: next + .seconds(8))
            }
        }
        if mayContinue() {
            if !syncing, activeScopedSends == 0 {
                let checkNow = ContinuousClock.now
                let nextDueAt = (lastMomentsSyncAt ?? checkNow) + .seconds(20)
                let due = momentsSyncHinted || lastMomentsSyncAt == nil || checkNow >= nextDueAt
                if due {
                    momentsSyncHinted = false
                    lastMomentsSyncAt = checkNow
                    await syncMomentsInteractionsInBackground(notify: true)
                    guard mayContinue() else { return false }
                    plan.scheduleMaintenance(at: checkNow + .seconds(20))
                } else {
                    plan.scheduleMaintenance(at: nextDueAt)
                }
            } else {
                plan.scheduleMaintenance(at: .now + .seconds(5))
            }
            _ = inbox.settlePendingVoices()
            startAutomaticMediaIfAllowed()
            if automaticMediaWaiting > 0, automaticMediaTask == nil,
               let eligibleAt = nextAutomaticMediaAfter, eligibleAt > .now {
                plan.scheduleMaintenance(at: eligibleAt)
            }
        }
        return mayContinue()
    }

    private func fetchOwnNickname(_ owner: NativeLink, inbox: DemoStore, request: UUID,
                                  generation: UInt64, plan: inout ForegroundInboxPlan) async {
        let reply = try? await owner.call(["action": "own_account_nickname", "generation": generation])
        guard receiving(owner, request, generation), self.inbox === inbox else { return }
        // "busy" comes from FFI admission before any RPC. Do not retry a
        // missing nickname, invalid result, timeout or transport failure.
        plan.nicknameAttempts = reply?.error == "busy" ? plan.nicknameAttempts + 1 : 3
        guard let reply, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "account_profile", reply.account == account, let nickname = reply.ownNickname,
              nickname != account, nickname == nickname.trimmingCharacters(in: .whitespacesAndNewlines),
              DirectoryCache.validLabel(nickname) else { return }
        ownNickname = nickname
    }

    func prioritizeContactName(_ chat: Chat, in store: DemoStore) {
        guard phase == .connected, appInForeground, inbox === store, !chat.isFileTransfer,
              store.currentTitle(chat) == chat.id, !displayedNamePeers.contains(chat.id) else { return }
        if displayedNamePeers.count >= 64 { displayedNamePeers.removeFirst() }
        displayedNamePeers.append(chat.id)
        receptionWake?.signal()
    }

    func prioritizeDirectoryBusinessTypes(in store: DemoStore) {
        guard phase == .connected, appInForeground, inbox === store else { return }
        let peers = store.pendingDirectoryBusinessTypes()
        guard !peers.isEmpty else { return }
        let preferred = Set(peers)
        displayedNamePeers = Array((peers + displayedNamePeers.filter { !preferred.contains($0) }).prefix(64))
        receptionWake?.signal()
    }

    private func readyForDirectoryNames(_ store: DemoStore, waitForAvatar: Bool = true) -> Bool {
        guard inbox === store, store.directoryStatus != .loading, !syncing, activeScopedSends == 0,
              !workingContactEdit, !updatingConversationMetadata, automaticMediaTask == nil,
              incomingCallNotice == nil, incomingConference == nil else { return false }
        #if os(iOS)
        guard voiceDisplay == nil, !waitForAvatar || !avatarInFlight else { return false }
        #endif
        return true
    }

    private func fetchDirectoryNames(
        _ peers: [String], owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64
    ) async -> Set<String> {
        let round = directoryNameRound
        updatingDirectoryNames = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingDirectoryNames = false }
        }
        guard let reply = try? await owner.call(["action":"directory_names", "generation":generation, "peers":peers]),
              receiving(owner, request, generation), self.inbox === inbox,
              round == directoryNameRound, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "directory_names", let rows = reply.directoryNames,
              inbox.rememberDirectoryNames(rows, requested: peers) else { return [] }
        // A missing or ID-only slot in a batch does not settle the name.
        // Recheck it on its own; only the exact single result can end the pass.
        return Set(rows.filter { peers.count == 1 || $0.preferredName != $0.id }.map(\.id))
    }

    private func updateContactChanges(
        _ work: ForegroundContactPlan.Work, owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64
    ) async -> Bool {
        guard receiving(owner, request, generation), self.inbox === inbox else { return false }
        let baseline = inbox.snapshot
        let checkpoint = baseline.contactChanges ?? .init()
        let input: [String: Any]
        switch work {
        case .page:
            input = ["action": "contact_changes", "generation": generation,
                     "contact_cursor": checkpoint.cursor.base64EncodedString(),
                     "message_cursor": baseline.cursor, "continuation": checkpoint.more]
        case .lookup(let peer):
            input = ["action": "contact_change_lookup", "generation": generation, "peer": peer]
        }
        updatingContactChanges = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingContactChanges = false }
        }
        guard let reply = try? await owner.call(input), receiving(owner, request, generation),
              acceptsRead(reply, owner: owner, request: request), self.inbox === inbox else { return false }
        switch work {
        case .page:
            guard reply.kind == "contact_changes", let page = reply.contactChanges else { return false }
            return inbox.applyContactChanges(page, since: baseline)
        case .lookup(let peer):
            guard reply.kind == "contact_observation", let row = reply.contactObservation else { return false }
            let committed = inbox.applyContactChangeObservation(row, peer: peer, since: baseline)
            #if os(iOS)
            if committed, inbox.isContactRemoved(peer) {
                avatarDiskCache?.invalidate(.init(peer: peer, room: nil))
                avatarCache.invalidate { $0.peer == peer }
            }
            #endif
            return committed
        }
    }

    func refresh() async {
        await yieldAutomaticMedia()
        let generation = appInForeground && receptionGeneration != 0 ? receptionGeneration : nil
        _ = await performRefresh(foreground: generation)
    }

    private func performRefresh(foreground: UInt64? = nil, messageNoticeSince: Date? = nil, quietCatchUp: Bool = false,
                                passive: Bool = false) async -> Bool {
        guard (appInForeground || passive), phase == .connected, !syncing, activeScopedSends == 0,
              passive || !isPhoneDirectSetup || directNetworkAvailable != false,
              let owner = link, let inbox else { return false }
        let request = lease
        let sceneEpoch = receptionSceneEpoch
        let allowed = {
            guard self.receptionSceneEpoch == sceneEpoch else { return false }
            if let foreground {
                return passive ? self.passivelyReceiving(owner, request, foreground) : self.receiving(owner, request, foreground)
            }
            return self.appInForeground && self.current(owner, request) &&
                self.phase == .connected && !Task.isCancelled
        }
        guard allowed() else { return false }
        lastSyncTransport = nil
        let catchingUp = quietCatchUp || inbox.moreMessagesPending
        let now = Date.now.timeIntervalSince1970
        let mediaArrivalWindow: ClosedRange<TimeInterval>? = if quietCatchUp,
            let boundary = mediaCatchUpFrom, boundary.account == account {
            min(now, max(now - 24 * 3600, boundary.date.timeIntervalSince1970 - 5))...(now + 5)
        } else { nil }
        let queueNewMedia = (!quietCatchUp || mediaArrivalWindow != nil) && !mediaClearingPending &&
            !cleaningLocalStorage && inbox.mediaDownloadPolicy.mode != .off && !inbox.snapshot.cursor.isEmpty
        let canCheckForegroundNotice = !passive && messageNoticeSince != nil
        let canAnnounceInBackground = passive && messageNoticeSince != nil && inbox.foregroundChatAlertsEnabled && !catchingUp
        let knownForLiveEvent: Set<MessageKey>? = if foreground != nil, !inbox.snapshot.cursor.isEmpty,
                                                     canCheckForegroundNotice || canAnnounceInBackground,
                                                     let started = messageNoticeSince {
            Set(inbox.recentNoticeRows(since: max(started.addingTimeInterval(-2), Date.now.addingTimeInterval(-120))).lazy
                .filter { $0.attachedVoice?.streamState != .pending }.map(\.key))
        } else { nil }
        syncing = true
        defer {
            if current(owner, request) {
                syncing = false
                if foreground == nil { startAutomaticMediaIfAllowed() }
            }
        }
        let admitCallEvents = !passive && !catchingUp && foreground != nil && !inbox.snapshot.cursor.isEmpty
        var callEvents: [ForegroundCallEvent] = []
        await inbox.refreshLive(authorized: allowed, queueReceivedMedia: queueNewMedia, mediaArrivalWindow: mediaArrivalWindow, didCommit: {
            if queueNewMedia && allowed() { downloadQueueRevision = UUID() }
            if let foreground, allowed() {
                owner.updatePushCursor(inbox.snapshot.cursor, generation: foreground)
            }
            if passive {
                #if os(iOS)
                if allowed(), let started = messageNoticeSince {
                    self.deliverBackgroundMessageNotice(in: inbox, excluding: knownForLiveEvent, since: started)
                }
                #endif
                return
            }
            guard allowed(), self.inbox === inbox else { return }
            let noticeBaseline = self.foregroundNoticeDrain.committed(automatically: canCheckForegroundNotice,
                                                                         known: knownForLiveEvent,
                                                                         hasMore: inbox.moreMessagesPending)
            // A later burst can recall a message admitted in this burst.
            guard !inbox.moreMessagesPending else { return }
            if admitCallEvents { self.applyIncomingCallEvents(callEvents) }
            if let started = messageNoticeSince, let noticeBaseline {
                if let outcome = inbox.foregroundChatAlertDecision(excluding: noticeBaseline, since: started) {
                    switch outcome {
                    case .show(let key): self.showForegroundChatNotice(key)
                    case .skip(let reason): self.foregroundMessageDiagnostic = reason.rawValue
                    }
                }
            }
        }) { cursor in
            guard allowed() else { throw NativeIssue.unavailable }
            var input: [String: Any] = ["action": "sync", "cursor": cursor]
            if let foreground {
                input["action"] = passive ? "passive_sync" : "foreground_sync"
                input["generation"] = foreground
            }
            let reply: NativeReply
            do { reply = try await owner.call(input) }
            catch { throw InboxReceiveCode.page }
            guard allowed() else { throw NativeIssue.unavailable }
            self.lastSyncTransport = reply.syncTransport.flatMap { ["LONG", "SHORT"].contains($0) ? $0 : nil }
            if reply.error == "approval_required" || reply.error == "account_mismatch" {
                if !passive { self.endRejectedConnection(reply.error) }
                throw NativeIssue.unavailable
            }
            guard reply.kind == "page", let page = reply.page else {
                switch reply.error {
                case "transport_unavailable":
                    self.directSyncUnreachable = self.isPhoneDirectSetup
                    throw InboxReceiveCode.transport
                case "rejected": throw InboxReceiveCode.service
                case "busy", "cancelled": throw InboxReceiveCode.busy
                default: throw InboxReceiveCode.page
                }
            }
            self.directSyncUnreachable = false
            #if os(iOS)
            self.directRenewedAfterSessionRejection = false
            #endif
            if admitCallEvents, let arrivals = page.callEvents, arrivals.count <= 16 {
                callEvents.append(contentsOf: arrivals)
            }
            return page
        }
        guard allowed() else { return false }
        if passive { return inbox.lastReceiveCode != nil }
        switch inbox.status {
        case .continuing:
            trimAutomaticMedia(inbox)
            return true
        case .caughtUp, .updated:
            if quietCatchUp && mediaCatchUpFrom?.account == account { mediaCatchUpFrom = nil }
            trimAutomaticMedia(inbox)
            if queueNewMedia, !inbox.usesIndexedHistory {
                enqueueAutomaticMedia(inbox.lastReceivedRows.filter {
                    mediaArrivalWindow?.contains($0.timestamp) ?? true
                }, inbox: inbox)
            }
            return true
        default: return false
        }
    }
}


// Owns the wake/timer mechanics, never an account, connection, or UI store.
// The supplied pass must revalidate the account owner before publishing.
@MainActor
private enum WorkspaceReceiveLoop {
    enum Next {
        case stop
        case continueImmediately
        case wait(until: ContinuousClock.Instant?)
    }

    static func run(wake: ForegroundReceiveWake, registered: Bool, starting initial: ForegroundInboxPlan,
                    pass: (Bool, inout ForegroundInboxPlan) async -> Next) async {
        var plan = initial
        plan.liveSince = .now
        if !registered { plan.unregisteredCheckAt = .now + .seconds(10) }
        var signals = wake.events.makeAsyncIterator()
        while !Task.isCancelled {
            switch await pass(wake.takeNativeSignal(), &plan) {
            case .stop: return
            case .continueImmediately: continue
            case .wait(let deadline):
                let timer = deadline.map { deadline in
                    Task {
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        if !Task.isCancelled { wake.signal() }
                    }
                }
                let signal: Void? = await signals.next()
                timer?.cancel()
                if signal == nil { return }
            }
        }
    }
}
