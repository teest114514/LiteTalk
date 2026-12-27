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
        guard appInForeground, phase == .connected, !scheduledRenewalRunning, receptionTask == nil, let owner = link,
              !isPhoneDirectSetup || directNetworkAvailable != false else { return }
        let generation = owner.setPushForeground(true)
        guard generation != 0 else { return }
        let request = lease
        receptionGeneration = generation
        miniProgramBindings.foreground(owner)
        restoreMiniProgramPackages(owner, request: request, generation: generation)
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
        return plan.nextWake(at: now, busy: syncing || updatingOpenIMContacts || syncingMomentsInteractions || activeScopedSends != 0, storageLimited: inbox?.status == .storageLimit)
    }

    func stopForegroundReception(preservingCall: Bool = false) {
        miniProgramBindings.foreground(nil)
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
        manualContactSyncHint = false
        lastPinStateRefreshAt = nil
        peerStatusCheckedAt.removeAll()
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
        if manualContactSyncHint {
            manualContactSyncHint = false
            plan.contacts.hinted = true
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
        let busy = syncing || updatingOpenIMContacts || syncingMomentsInteractions || activeScopedSends != 0
        if !busy, !plan.started, plan.nextStart.map({ now >= $0 }) ?? true {
            let reply = try? await owner.receive(.init(.start, generation: generation, cursor: inbox.snapshot.cursor))
            guard mayContinue() else { return false }
            if reply?.kind == "push_started" {
                renewalEvidence.accepted("push")
                plan.started = true
                plan.liveSince = .now
                plan.needsPushSnapshot = true
            } else {
                if reply?.error == "approval_required" || reply?.error == "account_mismatch" {
                    endRejectedConnection(reply?.error, source: "push")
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
        if current.favoritesPending == true { cloudFavoritesHint = UUID() }
        if current.typingPushesPending == true {
            await drainRemoteTypingPushes(owner: owner, generation: generation)
        }
        plan.observe(current, backlog: inbox.moreMessagesPending, hasCursor: !inbox.snapshot.cursor.isEmpty, at: .now)
        if inbox.status != .storageLimit, plan.shouldHeartbeat(at: .now, busy: syncing || updatingOpenIMContacts || syncingMomentsInteractions || activeScopedSends != 0) {
            let reply = try? await owner.receive(.init(.heartbeat, generation: generation, cursor: inbox.snapshot.cursor))
            guard mayContinue(), self.inbox === inbox else { return false }
            if reply?.error == "approval_required" || reply?.error == "account_mismatch" {
                endRejectedConnection(reply?.error, source: "heartbeat")
                return false
            }
            let result: ForegroundInboxPlan.HeartbeatResult
            if reply?.kind == "heartbeat", let heartbeat = reply?.heartbeat {
                directSyncUnreachable = false
                renewalEvidence.accepted("heartbeat")
                if heartbeat.openIMSyncPending == true { plan.openIMSyncHint = true }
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
        if inbox.status != .storageLimit, plan.shouldRefresh(at: ContinuousClock.now, busy: syncing || updatingOpenIMContacts || syncingMomentsInteractions || activeScopedSends != 0) {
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
            if inbox.directoryStatus == .partial {
                plan.scheduleMaintenance(at: .now + .seconds(3))
            } else if inbox.directoryStatus == .updated {
                if !plan.pending, !inbox.moreMessagesPending, !syncing, !syncingMomentsInteractions,
                   !updatingOpenIMContacts, !workingContactEdit, activeScopedSends == 0 {
                    await syncOpenIMContacts(force: true)
                    guard mayContinue() else { return false }
                }
                if inbox.snapshot.contactChanges?.pending.isEmpty == false {
                    plan.scheduleMaintenance(at: .now + .seconds(2))
                }
            }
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
            if let room = plan.groupRosters.take(requirements, at: .now, failures: inbox.snapshot.directory?.rosterFailures ?? [:]) {
                _ = await refreshRoster(room, foreground: generation)
                guard mayContinue() else { return false }
                inbox.recordGroupRefreshFailure(room, version: requirements[room], detail: false)
                plan.groupRosters.completed(room, remaining: inbox.snapshot.directory?.rosterRefreshVersions?[room], at: .now)
                plan.scheduleMaintenance(at: .now + .seconds(3))
                return mayContinue()
            }
            let details = (inbox.snapshot.directory?.announcementRefreshVersions ?? [:]).filter {
                inbox.canReadLocalThread($0.key) && inbox.snapshot.directory?.rosterVersion($0.key) != nil &&
                    inbox.snapshot.directory?.rosterRefreshVersions?[$0.key] == nil
            }
            if let room = plan.groupDetails.take(details, at: .now, failures: inbox.snapshot.directory?.announcementFailures ?? [:]) {
                await refreshGroupAnnouncement(room, owner: owner, inbox: inbox, lease: request, generation: generation)
                guard mayContinue() else { return false }
                inbox.recordGroupRefreshFailure(room, version: details[room], detail: true)
                plan.groupDetails.completed(room, remaining: inbox.snapshot.directory?.announcementRefreshVersions?[room], at: .now)
                plan.scheduleMaintenance(at: .now + .seconds(3))
                return mayContinue()
            }
            for next in [plan.groupRosters.nextRetry, plan.groupDetails.nextRetry].compactMap({ $0 }) {
                plan.scheduleMaintenance(at: max(next, .now + .seconds(1)))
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
        if inbox.snapshot.openIMSyncPending == true { plan.openIMSyncHint = true }
        let login = openIMContactsSyncedLease != request && !inbox.snapshot.cursor.isEmpty
        let queued = inbox.snapshot.directory?.openIMRefresh?.isEmpty == false
        if mayContinue(), login || queued || plan.openIMContactHint != nil || plan.openIMSyncHint {
            if !plan.pending, !inbox.moreMessagesPending, !syncing, !syncingMomentsInteractions,
               !updatingOpenIMContacts, !workingContactEdit, activeScopedSends == 0,
               plan.openIMRetryAt.map({ $0 <= .now }) ?? true {
                let sequence = login ? nil : plan.openIMContactHint
                let legacy = !login && sequence == nil && plan.openIMSyncHint
                let lookup = !login && sequence == nil && !legacy
                await syncOpenIMContacts(force: true, notify: sequence, legacy: legacy, refreshOnly: lookup)
                guard mayContinue() else { return false }
                if openIMSyncError == nil {
                    if sequence != nil { plan.openIMContactHint = nil }
                    if login || legacy { plan.openIMSyncHint = false }
                    plan.openIMFailures = 0
                    plan.openIMRetryAt = inbox.snapshot.directory?.openIMRefresh?.isEmpty == false ? .now + .seconds(30) : nil
                } else {
                    plan.openIMFailures = min(6, plan.openIMFailures + 1)
                    plan.openIMRetryAt = .now + .seconds(10 * plan.openIMFailures)
                }
            }
            if openIMContactsSyncedLease != request || plan.openIMContactHint != nil || plan.openIMSyncHint ||
               inbox.snapshot.directory?.openIMRefresh?.isEmpty == false {
                plan.scheduleMaintenance(at: max(plan.openIMRetryAt ?? .now, .now + .seconds(2)))
            }
        }
        if mayContinue(), plan.clawbotSyncHint || plan.clawbotContactHint {
            if !plan.pending, !inbox.moreMessagesPending, !syncing, !syncingMomentsInteractions,
               !updatingOpenIMContacts, !syncingClawBot, activeScopedSends == 0,
               plan.clawbotRetryAt.map({ $0 <= .now }) ?? true {
                var ok = true
                if plan.clawbotSyncHint {
                    let cleared = await syncClawBotPages(owner: owner, inbox: inbox, request: request, generation: generation)
                    guard mayContinue() else { return false }
                    if cleared {
                        plan.clawbotSyncHint = false
                    } else {
                        ok = false
                    }
                }
                if plan.clawbotContactHint {
                    let chats = inbox.knownConversationIDs().filter { $0.hasSuffix("@weclaw") }
                    if chats.isEmpty {
                        plan.clawbotContactHint = false
                    } else {
                        let res = await callMobileFeature("clawbot_contacts", params: ["chats": chats])
                        guard mayContinue() else { return false }
                        if case .success(let reply) = res, let rows = reply.clawbotContacts {
                            _ = inbox.rememberClawBotContacts(rows)
                            plan.clawbotContactHint = false
                        } else {
                            ok = false
                        }
                    }
                }
                if ok {
                    plan.clawbotFailures = 0
                    plan.clawbotRetryAt = nil
                } else {
                    plan.clawbotFailures = min(6, plan.clawbotFailures + 1)
                    plan.clawbotRetryAt = .now + .seconds(10 * plan.clawbotFailures)
                }
            }
            if plan.clawbotSyncHint || plan.clawbotContactHint {
                plan.scheduleMaintenance(at: max(plan.clawbotRetryAt ?? .now, .now + .seconds(2)))
            }
        }
        if mayContinue() {
            let pendingMoments = momentsSyncHinted || inbox.snapshot.momentsSyncPending == true
            if pendingMoments {
                let retry = momentsFeed.lastMomentsSyncError == nil ? nil : lastMomentsSyncAt?.advanced(by: .seconds(20))
                if !plan.pending, !inbox.moreMessagesPending, !syncing, !syncingMomentsInteractions,
                   !updatingOpenIMContacts, activeScopedSends == 0, retry.map({ $0 <= .now }) ?? true {
                    momentsSyncHinted = false
                    lastMomentsSyncAt = .now
                    await syncMomentsInteractionsInBackground(notify: true)
                    guard mayContinue() else { return false }
                    if momentsFeed.lastMomentsSyncError != nil { momentsSyncHinted = true }
                }
                if momentsSyncHinted || inbox.snapshot.momentsSyncPending == true {
                    plan.scheduleMaintenance(at: .now + .seconds(momentsFeed.lastMomentsSyncError == nil ? 2 : 20))
                }
            }
            _ = inbox.settlePendingVoices()
            startAutomaticMediaIfAllowed()
            if automaticMediaWaiting > 0, automaticMediaTask == nil,
               let eligibleAt = nextAutomaticMediaAfter, eligibleAt > .now {
                plan.scheduleMaintenance(at: eligibleAt)
            }
            if !plan.pending, !inbox.moreMessagesPending, !scheduledRenewalRunning {
                if nextScheduledRenewalCheckAt.map({ $0 <= .now }) ?? true {
                    if triggerScheduledSessionRenewalIfDue(owner: owner, request: request) {
                        return false
                    }
                    if let retryAt = nextScheduledRenewalCheckAt {
                        plan.scheduleMaintenance(at: retryAt)
                    } else if let schedule = loadSessionRenewalSchedule() {
                        let remaining = schedule.dueAt() - Date.now.timeIntervalSince1970
                        if remaining > 0 {
                            let delay = Int(min(remaining, 15 * 60).rounded(.up))
                            plan.scheduleMaintenance(at: .now + .seconds(max(1, delay)))
                        }
                    }
                } else if let retryAt = nextScheduledRenewalCheckAt {
                    plan.scheduleMaintenance(at: retryAt)
                }
            }
        }
        return mayContinue()
    }

    private func syncClawBotPages(owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64) async -> Bool {
        syncingClawBot = true
        defer { syncingClawBot = false }
        let cursorKey = "xiaomei.clawbot.cursor.\(account)"
        var cursor = UserDefaults.standard.string(forKey: cursorKey) ?? ""
        for _ in 0..<8 {
            guard receiving(owner, request, generation), self.inbox === inbox else { return false }
            let params: [String: Any] = cursor.isEmpty ? [:] : ["position_base64": cursor]
            let res = await callMobileFeature("clawbot_sync", params: params)
            guard receiving(owner, request, generation), self.inbox === inbox else { return false }
            guard case .success(let reply) = res, let payload = reply.clawbotSync else {
                return false
            }
            let hasPayload = !payload.messages.isEmpty || !(payload.recalls ?? []).isEmpty || !(payload.readControls ?? []).isEmpty || !(payload.securityChecks ?? []).isEmpty
            if hasPayload {
                let page = SyncPage.clawBot(
                    cursor: inbox.snapshot.cursor,
                    messages: payload.messages,
                    deferred: payload.deferred ?? [],
                    recalls: payload.recalls,
                    readCutoffs: payload.readCutoffs,
                    readControls: payload.readControls,
                    recallOffsets: payload.recallOffsets,
                    securityChecks: payload.securityChecks
                )
                var committed = false
                await inbox.refreshLive(
                    authorized: { self.receiving(owner, request, generation) && self.inbox === inbox },
                    queueReceivedMedia: false,
                    didCommit: { committed = true }
                ) { _ in page }
                guard committed else { return false }
            }
            if !payload.positionBase64.isEmpty && cursor != payload.positionBase64 {
                cursor = payload.positionBase64
                UserDefaults.standard.set(cursor, forKey: cursorKey)
            }
            if !payload.hasMore {
                return true
            }
        }
        return false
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
        if inbox.snapshot.directory?.contacts[account] == nil {
            _ = await refreshContact(account)
        }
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
        var priorDigests: [String: String] = [:]
        for peer in peers {
            if let digest = inbox.snapshot.directory?.contacts[peer]?.avatarDigest {
                priorDigests[peer] = digest
            }
        }
        guard let reply = try? await owner.call(["action":"directory_names", "generation":generation, "peers":peers]),
              receiving(owner, request, generation), self.inbox === inbox,
              round == directoryNameRound, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "directory_names", let rows = reply.directoryNames,
              inbox.rememberDirectoryNames(rows, requested: peers) else { return [] }
        #if os(iOS)
        var invalidated = false
        for row in rows {
            if invalidateAvatarIfDigestChanged(
                peer: row.id,
                previousDigest: priorDigests[row.id],
                newDigest: row.avatarDigest,
                bumpEpoch: false
            ) {
                invalidated = true
            }
        }
        if invalidated {
            avatarEpoch = UUID()
        }
        #endif
        // A missing or ID-only slot in a batch does not settle the name.
        // Recheck it on its own; only the exact single result can end the pass.
        return Set(rows.filter { peers.count == 1 || $0.preferredName != $0.id }.map(\.id))
    }

    private func updateContactChanges(
        _ work: ForegroundContactPlan.Work, owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64
    ) async -> Bool {
        guard receiving(owner, request, generation), self.inbox === inbox else { return false }
        updatingContactChanges = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingContactChanges = false }
        }
        // Recovery may retire a queued lookup. Recheck the exact peer before
        // sending any read request, including after a response was staged.
        let recovered = await inbox.receiveContactPage(nil, since: inbox.snapshot) {
            self.receiving(owner, request, generation) && self.inbox === inbox
        }
        guard recovered, receiving(owner, request, generation), self.inbox === inbox else { return false }
        let baseline = inbox.snapshot
        let checkpoint = baseline.contactChanges ?? .init()
        let input: [String: Any]
        switch work {
        case .page:
            input = ["action": "contact_changes", "generation": generation,
                     "contact_cursor": checkpoint.cursor.base64EncodedString(),
                     "message_cursor": baseline.cursor, "continuation": checkpoint.more]
        case .lookup(let peer):
            guard checkpoint.pending.contains(peer) else { return true }
            input = ["action": "contact_change_lookup", "generation": generation, "peer": peer]
        }
        guard let reply = try? await owner.call(input), receiving(owner, request, generation),
              acceptsRead(reply, owner: owner, request: request), self.inbox === inbox else { return false }
        switch work {
        case .page:
            guard reply.kind == "contact_changes", let page = reply.contactChanges else { return false }
            return await inbox.receiveContactPage(page, since: baseline) {
                self.receiving(owner, request, generation) && self.inbox === inbox
            }
        case .lookup(let peer):
            guard reply.kind == "contact_observation", let row = reply.contactObservation else { return false }
            let previousDigest = baseline.directory?.contacts[peer]?.avatarDigest
            let committed = await inbox.receiveContactObservation(row, peer: peer, since: baseline) {
                self.receiving(owner, request, generation) && self.inbox === inbox
            }
            #if os(iOS)
            if committed {
                let removedWithoutThread = inbox.isContactRemoved(peer) && !inbox.canViewLocalThread(peer)
                if removedWithoutThread || invalidateAvatarIfDigestChanged(
                    peer: peer,
                    previousDigest: previousDigest,
                    newDigest: row.profile.avatarDigest
                ) {
                    avatarDiskCache?.invalidate(.init(peer: peer, room: nil))
                    avatarCache.invalidate { $0.peer == peer }
                    if removedWithoutThread {
                        avatarEpoch = UUID()
                    }
                }
            }
            #endif
            return committed
        }
    }

    func refresh() async {
        await yieldAutomaticMedia()
        manualContactSyncHint = true
        receptionWake?.signal()
        let generation = appInForeground && receptionGeneration != 0 ? receptionGeneration : nil
        _ = await performRefresh(foreground: generation)
    }

    private func performRefresh(foreground: UInt64? = nil, messageNoticeSince: Date? = nil, quietCatchUp: Bool = false,
                                passive: Bool = false) async -> Bool {
        guard (appInForeground || passive), phase == .connected, !syncing, !updatingOpenIMContacts,
              !syncingMomentsInteractions, activeScopedSends == 0,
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
        let admitMigrationEvents = !passive && !inbox.snapshot.cursor.isEmpty
        var callEvents: [ForegroundCallEvent] = []
        var migrationEvents: [IncomingMobileMigrationEvent] = []
        var ownProfileUpdates: [OwnProfileSyncUpdate] = []
        await inbox.refreshLive(authorized: allowed, queueReceivedMedia: queueNewMedia, mediaArrivalWindow: mediaArrivalWindow, didCommit: {
            #if os(iOS)
            if allowed() { self.applyMomentNoticeReads(in: inbox) }
            #endif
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
            let unresolvedAppPeers = inbox.knownConversationIDs().filter { peer in
                peer.hasSuffix("@app") &&
                    (inbox.snapshot.directory?.contacts[peer]?.preferredName ?? peer) == peer &&
                    !self.displayedNamePeers.contains(peer)
            }
            if !unresolvedAppPeers.isEmpty {
                let preferred = Set(unresolvedAppPeers)
                self.displayedNamePeers = Array((unresolvedAppPeers.sorted() + self.displayedNamePeers.filter { !preferred.contains($0) }).prefix(64))
                self.receptionWake?.signal()
            }
            let noticeBaseline = self.foregroundNoticeDrain.committed(automatically: canCheckForegroundNotice,
                                                                         known: knownForLiveEvent,
                                                                         hasMore: inbox.moreMessagesPending)
            if admitMigrationEvents, !migrationEvents.isEmpty {
                self.applyIncomingMobileMigrationEvents(migrationEvents)
                migrationEvents.removeAll(keepingCapacity: true)
            }
            if !ownProfileUpdates.isEmpty {
                self.applyIncomingOwnProfileUpdates(ownProfileUpdates)
                ownProfileUpdates.removeAll(keepingCapacity: true)
            }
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
            self.lastSyncTransport = nil
            var input: [String: Any] = ["action": "sync", "cursor": cursor]
            if let foreground {
                input["action"] = passive ? "passive_sync" : "foreground_sync"
                input["generation"] = foreground
                if !passive, inbox.pageRecovery.take(at: cursor, foreground: self.appInForeground) {
                    input["recover_short"] = true
                }
            }
            let reply: NativeReply
            do { reply = try await owner.call(input) }
            catch is CancellationError { throw CancellationError() }
            catch is DecodingError { throw InboxReceiveCode.decoding }
            catch { throw InboxReceiveCode.bridge }
            guard allowed() else { throw NativeIssue.unavailable }
            self.lastSyncTransport = reply.syncTransport.flatMap { ["LONG", "SHORT"].contains($0) ? $0 : nil }
            if reply.error == "approval_required" || reply.error == "account_mismatch" {
                if !passive { self.endRejectedConnection(reply.error, source: "newSync") }
                throw NativeIssue.unavailable
            }
            guard reply.kind == "page", let page = reply.page else {
                switch reply.error {
                case "transport_unavailable":
                    self.directSyncUnreachable = self.isPhoneDirectSetup
                    throw InboxReceiveCode.transport
                case "rejected": throw InboxReceiveCode.service
                case "busy", "cancelled": throw InboxReceiveCode.busy
                default:
                    let failure = InboxReceiveCode.nativeFailure(reply.error)
                    if !passive {
                        inbox.pageRecovery.observe(failure, at: cursor, transport: self.lastSyncTransport)
                    }
                    throw failure
                }
            }
            inbox.pageRecovery = InboxPageRecovery()
            self.directSyncUnreachable = false
            self.renewalEvidence.accepted("newSync")
            if admitCallEvents, let arrivals = page.callEvents, arrivals.count <= 16 {
                callEvents.append(contentsOf: arrivals)
            }
            if admitMigrationEvents, let migrations = page.migrationEvents, migrations.count <= 16 {
                migrationEvents.append(contentsOf: migrations)
            }
            if let profileUpdates = page.ownProfileUpdates, !profileUpdates.isEmpty {
                ownProfileUpdates.append(contentsOf: profileUpdates)
            }
            for message in page.messages where !message.outgoing {
                self.clearRemoteTyping(for: message.threadID)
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
            if appInForeground {
                let priorThrough = inbox.snapshot.momentReadThrough
                let priorReset = inbox.snapshot.momentReadReset
                await inbox.maintainProjection { allowed() && self.appInForeground && self.inbox === inbox }
                guard allowed() else { return false }
                #if os(iOS)
                if appInForeground, self.inbox === inbox,
                   priorThrough != inbox.snapshot.momentReadThrough || priorReset != inbox.snapshot.momentReadReset {
                    applyMomentNoticeReads(in: inbox)
                }
                #endif
            }
            trimAutomaticMedia(inbox)
            if queueNewMedia, !inbox.usesIndexedHistory {
                enqueueAutomaticMedia(inbox.lastMediaArrivals.filter {
                    mediaArrivalWindow?.contains($0.timestamp) ?? true
                }, inbox: inbox)
            }
            return true
        default: return false
        }
    }

    private func drainRemoteTypingPushes(owner: NativeLink, generation: UInt64) async {
        guard let reply = try? await owner.callForwarded([
            "action": "take_typing_pushes",
            "generation": generation
        ]), reply.kind == "typing_pushes", let pushes = reply.typingPushes, !pushes.isEmpty else {
            return
        }
        guard phase == .connected, receptionGeneration == generation else { return }
        applyRemoteTyping(pushes)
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
