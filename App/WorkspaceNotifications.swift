import ChatCore
import WeChatTransport
import CoreGraphics
import Foundation
import Network
#if os(iOS)
import AudioToolbox
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UserNotifications
#endif

extension NativeWorkspace {
    func applyIncomingOwnProfileUpdates(_ updates: [OwnProfileSyncUpdate]) {
        guard !updates.isEmpty else { return }
        var avatarChanged = false
        for update in updates {
            if let nick = update.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
                ownNickname = nick
            }
            if update.bigHeadImgUrl != nil || update.smallHeadImgUrl != nil {
                avatarChanged = true
            }
            if let cover = update.momentsCoverUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cover.isEmpty,
               momentsFeed.coverURLByUser[account] != cover {
                momentsFeed.ownCoverLocalImage = nil
                momentsFeed.updateCover(for: account, url: cover, objectId: nil, post: nil)
            }
        }
        if avatarChanged {
            avatarCache.invalidate { $0.peer == account }
        }
        NotificationCenter.default.post(name: .xmOwnProfileDidSync, object: account)
    }

    func applyIncomingCallEvents(_ events: [ForegroundCallEvent]) {
        guard !events.isEmpty else { return }
        let now = ContinuousClock.now
        let ringtone = callNotices.apply(events, wall: Date(), at: now)
        scheduleCallNoticeExpiry()
        #if os(iOS)
        if let ringtone { startForegroundRinging(ringtone) }
        #endif
    }

    func applyIncomingMobileMigrationEvents(_ events: [IncomingMobileMigrationEvent]) {
        guard !events.isEmpty else { return }
        let nowSec = Int64(Date().timeIntervalSince1970)
        for event in events {
            if event.createTime > 0 && abs(nowSec - Int64(event.createTime)) > 300 {
                continue
            }
            if event.op == 17 {
                guard seenMobileMigrationIDs.insert(event.id).inserted else { continue }
                if seenMobileMigrationIDs.count > 128 {
                    seenMobileMigrationIDs.removeAll(keepingCapacity: true)
                    seenMobileMigrationIDs.insert(event.id)
                }
                guard activeMobileMigrationSheet == nil else { continue }
                incomingMobileMigrationExpiry?.cancel()
                incomingMobileMigration = event
                incomingMobileMigrationExpiry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(120)) } catch { return }
                    if self?.incomingMobileMigration?.id == event.id {
                        self?.incomingMobileMigration = nil
                    }
                }
            } else if event.op == 19 || event.op == 20 {
                if incomingMobileMigration != nil {
                    incomingMobileMigrationExpiry?.cancel()
                    incomingMobileMigrationExpiry = nil
                    incomingMobileMigration = nil
                }
            }
        }
    }

    func incomingMobileMigrationTargetLabel(_ event: IncomingMobileMigrationEvent) -> String {
        if let contact = event.contactName, !contact.isEmpty {
            let title = inbox?.chats.first(where: { $0.id == contact }).flatMap { inbox?.currentTitle($0) } ?? contact
            return AppLanguage.text("导出「\(title)」的聊天记录到本机")
        }
        return AppLanguage.text("手机正在请求迁移聊天记录到本机")
    }

    func acceptIncomingMobileMigration(_ event: IncomingMobileMigrationEvent) {
        incomingMobileMigrationExpiry?.cancel()
        incomingMobileMigrationExpiry = nil
        incomingMobileMigration = nil
        activeMobileMigrationSheet = event
    }

    func declineIncomingMobileMigration(_ event: IncomingMobileMigrationEvent) async {
        incomingMobileMigrationExpiry?.cancel()
        incomingMobileMigrationExpiry = nil
        incomingMobileMigration = nil
        await notifyMobileMigrationStop(code: 19, serverId: event.serverId)
    }

    func hideIncomingMobileMigrationNotice(_ id: String) {
        guard incomingMobileMigration?.id == id else { return }
        incomingMobileMigrationExpiry?.cancel()
        incomingMobileMigrationExpiry = nil
        incomingMobileMigration = nil
    }

    func showForegroundChatNotice(_ key: MessageKey) {
        foregroundChatNoticeExpiry?.cancel()
        let notice = ForegroundChatNotice(message: key, expires: .now.advanced(by: .seconds(8)))
        foregroundChatNotice = notice
        #if os(iOS)
        let playable = playForegroundChatSoundIfAllowed(notice)
        foregroundMessageDiagnostic = voiceDisplay != nil || incomingCallNotice != nil || incomingConference != nil
            ? "CALL-PRIORITY" : (playable ? "BANNER / SOUND-REQUESTED" : "BANNER / NO-SOUND")
        #else
        foregroundMessageDiagnostic = "BANNER"
        #endif
        foregroundChatNoticeExpiry = Task { [weak self] in
            do { try await Task.sleep(until: notice.expires, clock: .continuous) } catch { return }
            self?.dismissForegroundChatNotice(notice.id)
        }
    }

    #if os(iOS)
    private struct PersistedRingBackCache: Codable {
        var my: RingBackItemPayload?
        var friends: [String: RingBackItemPayload]
    }

    private var ringBackCacheDefaultsKey: String { "xm.ringback.cache.v1.\(account)" }

    func loadPersistedRingBackCacheIfNeeded() {
        guard ringBackCacheLoadedAccount != account else { return }
        ringBackCacheLoadedAccount = account
        guard let data = UserDefaults.standard.data(forKey: ringBackCacheDefaultsKey),
              let decoded = try? JSONDecoder().decode(PersistedRingBackCache.self, from: data) else {
            return
        }
        cachedMyRingBack = decoded.my
        cachedFriendRingBacks = decoded.friends
    }

    private func persistRingBackCache() {
        let snapshot = PersistedRingBackCache(my: cachedMyRingBack, friends: cachedFriendRingBacks)
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: ringBackCacheDefaultsKey)
        }
    }

    func updateRingBackCache(myRing: RingBackItemPayload?, friendRings: [RingBackItemPayload]?) {
        loadPersistedRingBackCacheIfNeeded()
        cachedMyRingBack = myRing
        if let friendRings {
            var next: [String: RingBackItemPayload] = [:]
            for item in friendRings {
                if let uname = item.friendUsername?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !uname.isEmpty {
                    next[uname.lowercased()] = item
                }
            }
            cachedFriendRingBacks = next
        }
        persistRingBackCache()
    }

    func scheduleRingBackCacheRefresh() {
        loadPersistedRingBackCacheIfNeeded()
        ringBackRefreshTask?.cancel()
        let generation = receptionGeneration
        ringBackRefreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
            guard let self, !Task.isCancelled, self.phase == .connected,
                  self.receptionGeneration == generation else { return }
            async let myRes = self.callMobileFeature("ringback_action", params: ["op": "my"])
            var allFriends: [RingBackItemPayload] = []
            var nextSeq: UInt64 = 0
            for page in 0..<4 {
                guard !Task.isCancelled, self.phase == .connected,
                      self.receptionGeneration == generation else { return }
                var params: [String: Any] = ["op": "friends"]
                if page > 0 && nextSeq > 0 {
                    params["cli_min_seq"] = nextSeq
                }
                guard case .success(let frReply) = await self.callMobileFeature("ringback_action", params: params),
                      let rb = frReply.ringBack else { break }
                allFriends.append(contentsOf: rb.items)
                guard rb.hasMore == true, let seq = rb.nextSeq, seq > 0, !rb.items.isEmpty else { break }
                nextSeq = seq
            }
            let myReply = await myRes
            guard !Task.isCancelled, self.phase == .connected,
                  self.receptionGeneration == generation else { return }
            let myItem: RingBackItemPayload? = if case .success(let r) = myReply {
                r.ringBack?.items.first
            } else {
                self.cachedMyRingBack
            }
            self.updateRingBackCache(myRing: myItem, friendRings: allFriends.isEmpty ? nil : allFriends)
        }
    }

    func resolveCachedIncomingRingBack(for caller: String, isGroup: Bool) -> (item: RingBackItemPayload, isExclusive: Bool)? {
        loadPersistedRingBackCacheIfNeeded()
        if !isGroup {
            let key = caller.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty, let friendItem = cachedFriendRingBacks[key], friendItem.isInvalid != true {
                return (friendItem, true)
            }
        }
        if let myItem = cachedMyRingBack, myItem.isInvalid != true {
            return (myItem, false)
        }
        return nil
    }

    private func resolvePlayableRingURL(for item: RingBackItemPayload) async -> URL? {
        if let audioStr = item.audioUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !audioStr.isEmpty,
           let url = URL(string: audioStr) {
            return url
        }
        if item.ringType == 2, !item.ringId.isEmpty {
            if let cachedPath = resolvedFinderRingPaths[item.ringId],
               FileManager.default.fileExists(atPath: cachedPath) {
                return URL(fileURLWithPath: cachedPath)
            }
            guard phase == .connected else { return nil }
            var params: [String: Any] = [
                "op": "resolve_finder",
                "ring_id": item.ringId,
                "ring_type": 2,
            ]
            if let nonce = item.finderNonceId, !nonce.isEmpty {
                params["finder_nonce_id"] = nonce
            }
            if let finderUser = item.finderUsername, !finderUser.isEmpty {
                params["username"] = finderUser
            }
            if case .success(let reply) = await callMobileFeature("ringback_action", params: params) {
                if let path = reply.finderVideo?.localPath, !path.isEmpty,
                   FileManager.default.fileExists(atPath: path) {
                    resolvedFinderRingPaths[item.ringId] = path
                    return URL(fileURLWithPath: path)
                }
                if let remote = reply.ringBack?.items.first?.audioUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !remote.isEmpty,
                   let url = URL(string: remote) {
                    return url
                }
            }
        }
        return nil
    }

    private func teardownRingPlayers(deactivateSession: Bool) {
        if let observer = activeRingTimeObserver {
            activeRingPlayer?.removeTimeObserver(observer)
            activeRingTimeObserver = nil
        }
        if let endObserver = activeRingEndObserver {
            NotificationCenter.default.removeObserver(endObserver)
            activeRingEndObserver = nil
        }
        activeRingStatusObserver?.invalidate()
        activeRingStatusObserver = nil
        activeRingPlayer?.pause()
        activeRingPlayer = nil
        activeRingFallbackPlayer?.stop()
        activeRingFallbackPlayer = nil
        if deactivateSession && activeRingSessionOwned && voiceDisplay == nil {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        activeRingSessionOwned = false
    }

    private func startLoopedRingPlayer(
        url: URL,
        startTs: UInt32,
        endTs: UInt32,
        outgoing: Bool,
        speakerEnabled: Bool,
        onFailed: @escaping @MainActor () -> Void
    ) {
        teardownRingPlayers(deactivateSession: false)
        let session = AVAudioSession.sharedInstance()
        do {
            if outgoing {
                var options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]
                if speakerEnabled { options.insert(.defaultToSpeaker) }
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
                try session.setActive(true)
                try session.overrideOutputAudioPort(speakerEnabled ? .speaker : .none)
            } else {
                try session.setCategory(.soloAmbient, mode: .default)
                try session.setActive(true)
            }
            activeRingSessionOwned = true
        } catch {
            // Fall through and let AVPlayer attempt playback or trigger failure fallback
        }

        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        let startCMTime = CMTime(seconds: Double(startTs), preferredTimescale: 600)
        if startTs > 0 {
            player.seek(to: startCMTime)
        }
        activeRingEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak player] _ in
            guard let player else { return }
            player.seek(to: startCMTime)
            player.play()
        }
        if endTs > startTs {
            let endSeconds = Double(endTs)
            activeRingTimeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                queue: .main
            ) { [weak player] current in
                guard let player else { return }
                if current.seconds >= endSeconds {
                    player.seek(to: startCMTime)
                    player.play()
                }
            }
        }
        activeRingStatusObserver = item.observe(\.status, options: [.new]) { item, _ in
            if item.status == .failed {
                Task { @MainActor in
                    onFailed()
                }
            }
        }
        activeRingPlayer = player
        player.play()
    }

    private func permitsForegroundRinging(_ ringtone: ForegroundCallNotices.Ringtone) -> Bool {
        appInForeground && phase == .connected && UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && voiceDisplay == nil && decliningCall == nil &&
            inbox?.permitsForegroundCallSound(ringtone) == true
    }

    private func startForegroundRinging(_ ringtone: ForegroundCallNotices.Ringtone) {
        guard foregroundRinging == nil, permitsForegroundRinging(ringtone),
              foregroundCallSoundPacer.take(ringtone) else { return }
        let generation = receptionGeneration
        let isGroup = ringtone.key.kind == .group
        let cachedMatch = resolveCachedIncomingRingBack(for: ringtone.thread, isGroup: isGroup)

        foregroundRinging = (ringtone, Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.teardownRingPlayers(deactivateSession: self.voiceDisplay == nil)
                if self.outgoingRingbackTask == nil {
                    self.activeCallRingtone = nil
                }
                if !Task.isCancelled {
                    self.foregroundRinging = nil
                }
            }

            var resolvedItem = cachedMatch?.item
            var isExclusive = cachedMatch?.isExclusive ?? false
            var playableURL: URL?

            if let item = resolvedItem {
                playableURL = await self.resolvePlayableRingURL(for: item)
            }

            if playableURL == nil && !isGroup && !Task.isCancelled &&
                self.receptionGeneration == generation &&
                self.permitsForegroundRinging(ringtone) {
                if case .success(let res) = await self.callMobileFeature("ringback_action", params: [
                    "op": "friend",
                    "username": ringtone.thread,
                    "is_sender": false,
                ]),
                   let liveItem = res.ringBack?.items.first(where: { $0.isInvalid != true }) {
                    resolvedItem = liveItem
                    isExclusive = liveItem.isExclusive ?? (liveItem.friendUsername != nil)
                    if isExclusive {
                        self.cachedFriendRingBacks[ringtone.thread.lowercased()] = liveItem
                    } else {
                        self.cachedMyRingBack = liveItem
                    }
                    self.persistRingBackCache()
                    playableURL = await self.resolvePlayableRingURL(for: liveItem)
                }
            }

            guard !Task.isCancelled, self.receptionGeneration == generation,
                  self.callNotices.presentedRingtone == ringtone,
                  self.permitsForegroundRinging(ringtone),
                  .now < ringtone.deadline else { return }

            var customPlaying = false
            var customFailed = false
            if let url = playableURL, let item = resolvedItem {
                self.activeCallRingtone = ActiveCallRingtoneInfo(
                    title: item.title,
                    author: item.author,
                    coverUrl: item.coverUrl,
                    isExclusive: isExclusive,
                    isOutgoingPeerRing: false
                )
                self.startLoopedRingPlayer(
                    url: url,
                    startTs: item.startTs ?? 0,
                    endTs: item.endTs ?? 0,
                    outgoing: false,
                    speakerEnabled: false
                ) {
                    customFailed = true
                }
                customPlaying = true
            }

            if customPlaying {
                while !Task.isCancelled && !customFailed {
                    guard self.receptionGeneration == generation,
                          self.callNotices.presentedRingtone == ringtone,
                          self.permitsForegroundRinging(ringtone),
                          .now < ringtone.deadline else { return }
                    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                    do { try await Task.sleep(for: .milliseconds(3500)) } catch { return }
                }
                if customFailed {
                    self.teardownRingPlayers(deactivateSession: false)
                    self.activeCallRingtone = nil
                }
            }

            guard let sound = ForegroundNoticeSound.incomingCall else { return }
            var cadence = ForegroundCallRingCadence(ringtone)
            while !Task.isCancelled {
                guard self.receptionGeneration == generation,
                      cadence.takePulse(presented: self.callNotices.presentedRingtone,
                                        allowed: self.permitsForegroundRinging(ringtone), at: .now)
                else { return }
                sound.playRingPulse()
                do { try await Task.sleep(until: cadence.nextPulse, clock: .continuous) } catch { return }
            }
        })
    }

    func stopForegroundRinging(deactivateSession: Bool = true) {
        foregroundRinging?.task.cancel()
        foregroundRinging = nil
        if outgoingRingbackTask == nil {
            activeCallRingtone = nil
            teardownRingPlayers(deactivateSession: deactivateSession)
        }
    }

    func startOutgoingRingback(callID: String, peer: String?, speakerEnabled: Bool) {
        stopOutgoingRingback(deactivateSession: false)
        let generation = receptionGeneration
        let wavURL = Bundle.main.url(forResource: "AgentWechatSoftRing", withExtension: "wav")

        func configureOutgoingSession(speaker: Bool) {
            let session = AVAudioSession.sharedInstance()
            var options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]
            if speaker { options.insert(.defaultToSpeaker) }
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            try? session.setActive(true)
            try? session.overrideOutputAudioPort(speaker ? .speaker : .none)
            activeRingSessionOwned = true
        }

        func playFallbackDialPulse() {
            guard let wavURL else { return }
            let speaker = voiceDisplay?.speakerEnabled ?? speakerEnabled
            configureOutgoingSession(speaker: speaker)
            if activeRingFallbackPlayer == nil {
                activeRingFallbackPlayer = try? AVAudioPlayer(contentsOf: wavURL)
                activeRingFallbackPlayer?.volume = 0.55
            }
            activeRingFallbackPlayer?.currentTime = 0
            activeRingFallbackPlayer?.play()
        }

        outgoingRingbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.teardownRingPlayers(deactivateSession: false)
                if self.foregroundRinging == nil {
                    self.activeCallRingtone = nil
                }
                if !Task.isCancelled {
                    self.outgoingRingbackTask = nil
                }
            }

            playFallbackDialPulse()

            var peerItem: RingBackItemPayload?
            var peerURL: URL?
            if let peer, !peer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               self.phase == .connected {
                if case .success(let res) = await self.callMobileFeature("ringback_action", params: [
                    "op": "friend",
                    "username": peer,
                    "is_sender": true,
                ]),
                   let item = res.ringBack?.items.first(where: { $0.isInvalid != true }) {
                    peerItem = item
                    peerURL = await self.resolvePlayableRingURL(for: item)
                }
            }

            guard !Task.isCancelled,
                  self.receptionGeneration == generation,
                  let current = self.voiceDisplay,
                  current.id == callID,
                  current.phase == .connecting || current.phase == .ringing else { return }

            var customFailed = false
            if let url = peerURL, let item = peerItem {
                self.activeRingFallbackPlayer?.stop()
                self.activeRingFallbackPlayer = nil
                self.activeCallRingtone = ActiveCallRingtoneInfo(
                    title: item.title,
                    author: item.author,
                    coverUrl: item.coverUrl,
                    isExclusive: item.isExclusive ?? (item.friendUsername != nil),
                    isOutgoingPeerRing: true
                )
                self.startLoopedRingPlayer(
                    url: url,
                    startTs: item.startTs ?? 0,
                    endTs: item.endTs ?? 0,
                    outgoing: true,
                    speakerEnabled: current.speakerEnabled
                ) {
                    customFailed = true
                }
                while !Task.isCancelled && !customFailed {
                    guard self.receptionGeneration == generation,
                          let active = self.voiceDisplay,
                          active.id == callID,
                          active.phase == .connecting || active.phase == .ringing else { return }
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                }
                if customFailed {
                    self.teardownRingPlayers(deactivateSession: false)
                    self.activeCallRingtone = nil
                }
            }

            while !Task.isCancelled {
                guard self.receptionGeneration == generation,
                      let active = self.voiceDisplay,
                      active.id == callID,
                      active.phase == .connecting || active.phase == .ringing else { return }
                if self.activeRingFallbackPlayer?.isPlaying != true {
                    playFallbackDialPulse()
                }
                do { try await Task.sleep(for: .milliseconds(2800)) } catch { return }
            }
        }
    }

    func updateOutgoingRingbackRoute(speakerEnabled: Bool) {
        guard outgoingRingbackTask != nil || activeRingSessionOwned else { return }
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(speakerEnabled ? .speaker : .none)
    }

    func stopOutgoingRingback(deactivateSession: Bool = false) {
        outgoingRingbackTask?.cancel()
        outgoingRingbackTask = nil
        if foregroundRinging == nil {
            activeCallRingtone = nil
            teardownRingPlayers(deactivateSession: deactivateSession)
        }
    }

    private func playForegroundChatSoundIfAllowed(_ notice: ForegroundChatNotice) -> Bool {
        guard appInForeground, phase == .connected, notice.id == foregroundChatNotice?.id,
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil,
              inbox?.permitsForegroundChatSound(notice.message) == true,
              let chime = ForegroundNoticeSound.message, foregroundChatSoundPacer.take(notice.message) else { return false }
        chime.play()
        return true
    }
    #endif

    func foregroundChatNoticeTarget(_ notice: ForegroundChatNotice) -> (DemoStore, Chat, MessageKey)? {
        guard appInForeground, phase == .connected, notice.id == foregroundChatNotice?.id,
              notice.expires > .now, let inbox,
              let (chat, key) = inbox.foregroundChatAlertTarget(notice.message) else { return nil }
        return (inbox, chat, key)
    }

    func dismissForegroundChatNotice(_ id: UUID? = nil) {
        if let id, foregroundChatNotice?.id != id { return }
        foregroundChatNoticeExpiry?.cancel()
        foregroundChatNoticeExpiry = nil
        foregroundChatNotice = nil
    }

    func scheduleCallNoticeExpiry() {
        mediaCallStateChanged()
        #if os(iOS)
        if let ringing = foregroundRinging, ringing.cue != callNotices.presentedRingtone {
            stopForegroundRinging()
        }
        #endif
        callNoticeExpiry?.cancel()
        callNoticeExpiry = nil
        if let deadline = callNotices.nextDeadline {
            let generation = receptionGeneration
            callNoticeExpiry = Task { @MainActor [weak self] in
                // Only read the local state of the exact presented offer.
                // The Rust call owner, not the UI, polls authenticated signaling.
                while let self, self.appInForeground, self.receptionGeneration == generation,
                      let notice = self.incomingCallNotice, let owner = self.link, .now < deadline {
                    let request = self.lease
                    let reply = try? await owner.call(["action": "voice_call_state",
                                                      "generation": generation, "id": notice.id])
                    guard !Task.isCancelled, self.receiving(owner, request, generation),
                          self.incomingCallNotice?.id == notice.id else { return }
                    if reply?.kind == "ringing_ended" {
                        self.hideIncomingCallNotice(notice.id)
                        return
                    }
                    let next = min(deadline, .now.advanced(by: .milliseconds(500)))
                    do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, self.receptionGeneration == generation else { return }
                self.callNoticeExpiry = nil
                self.callNotices.expire(at: .now)
                self.scheduleCallNoticeExpiry()
            }
        }
    }
    #if os(iOS)
    func deliverBackgroundMessageNotice(in store: DemoStore, excluding known: Set<MessageKey>?, since start: Date) {
        guard UIApplication.shared.applicationState == .background, UIApplication.shared.isProtectedDataAvailable,
              passivePhoneReceive, inbox === store else { return }
        let center = UNUserNotificationCenter.current()
        let badge = store.homeUnreadBadgeEnabled ? store.homeUnreadBadgeCount : nil
        if let known, let key = store.newestForegroundChatAlert(excluding: known, since: start) {
            let content = UNMutableNotificationContent()
            if let (chat, _) = store.foregroundChatAlertTarget(key) {
                let resolved = store.currentTitle(chat)
                if !resolved.isEmpty && resolved != chat.id {
                    content.title = resolved
                    let row = store.localReadMessage(key, thread: chat.id)
                    content.body = row.map { store.notificationSummary(for: $0) } ?? AppLanguage.text("发来一条新消息")
                } else {
                    content.title = AppLanguage.text("小而美")
                    content.body = AppLanguage.text("有一条新消息")
                }
            } else {
                content.title = AppLanguage.text("小而美")
                content.body = AppLanguage.text("有一条新消息")
            }
            if let badge { content.badge = NSNumber(value: badge) }
            if store.permitsForegroundChatSound(key) { content.sound = .default }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } else if let badge {
            center.setBadgeCount(badge) { _ in }
        }
    }

    func deliverLockedBackgroundHintNotice() {
        guard UIApplication.shared.applicationState == .background,
              passivePhoneReceive, lockedBackgroundAlertsAllowed else { return }
        let now = Date.now
        if let last = lastLockedHintNoticeAt, now.timeIntervalSince(last) < 20 { return }
        lastLockedHintNoticeAt = now
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.text("小而美")
        content.body = AppLanguage.text("收到新消息，解锁后查看")
        if lockedBackgroundSoundAllowed { content.sound = .default }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "xiaomei.locked-hint.\(Int(now.timeIntervalSince1970))", content: content, trigger: nil)
        )
    }

    func deliverMomentsInteractionNotice(_ items: [MomentInteraction]) {
        guard UIApplication.shared.isProtectedDataAvailable, !items.isEmpty else { return }
        let content = UNMutableNotificationContent()
        if let first = items.first {
            let resolvedAuthor: String = {
                if let store = inbox, let chat = store.chats.first(where: { $0.id == first.fromUsername }) {
                    let title = store.currentTitle(chat)
                    if !title.isEmpty && title != first.fromUsername { return title }
                }
                return first.fallbackAuthor
            }()
            if items.count == 1 {
                content.title = resolvedAuthor
                if first.kind == 2 && !first.content.isEmpty {
                    content.body = "\(first.actionSummary)\(first.content)"
                } else {
                    content.body = first.actionSummary
                }
            } else {
                content.title = AppLanguage.text("朋友圈新互动")
                content.body = "\(resolvedAuthor) 等 \(items.count) 条新互动消息"
            }
            content.sound = .default
            let suffix = String(first.id.prefix(16))
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "xiaomei.moments.\(suffix)", content: content, trigger: nil)
            )
        }
    }
    #endif
}

#if os(iOS)
/// Low-power, conflict-free background keep-alive using mixed zero-volume 8 kHz silent PCM.
/// Does not claim Now Playing or interrupt external media, and yields cleanly to calls/interruptions.
@MainActor
final class BackgroundAudioKeepAlive {
    static let enabledKey = "xiaomei.background-audio-keepalive.enabled.v1"
    static let pauseLowPowerKey = "xiaomei.background-audio-keepalive.pause-in-low-power.v1"

    var onResumeCheck: (() -> Void)?
    private(set) var active = false
    private(set) var pausedReason: String?

    private var player: AVAudioPlayer?
    private var sessionOwned = false
    private var observersInstalled = false
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
    private var resumeTask: Task<Void, Never>?

    deinit {
        for token in observerTokens { NotificationCenter.default.removeObserver(token) }
    }

    func startIfEligible(lowPowerAware: Bool) {
        resumeTask?.cancel()
        resumeTask = nil
        guard !active else { return }
        if ProcessInfo.processInfo.thermalState == .critical {
            pausedReason = "设备温度过高已暂停"
            return
        }
        if lowPowerAware && ProcessInfo.processInfo.isLowPowerModeEnabled {
            pausedReason = "低电量模式已暂停"
            return
        }
        installObserversIfNeeded()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            sessionOwned = true
            let audioPlayer = try preparedPlayer()
            audioPlayer.numberOfLoops = -1
            audioPlayer.volume = 0.0
            audioPlayer.prepareToPlay()
            if audioPlayer.play() {
                active = true
                pausedReason = nil
            } else {
                deactivateSessionIfOwned()
            }
        } catch {
            deactivateSessionIfOwned()
        }
    }

    func stop() {
        resumeTask?.cancel()
        resumeTask = nil
        player?.pause()
        player?.currentTime = 0
        active = false
        pausedReason = nil
        deactivateSessionIfOwned()
    }

    private func deactivateSessionIfOwned() {
        guard sessionOwned else { return }
        sessionOwned = false
        // Omit .notifyOthersOnDeactivation when mixing so external playback is untouched.
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    private func preparedPlayer() throws -> AVAudioPlayer {
        if let player { return player }
        let created = try AVAudioPlayer(data: Self.makeSilentWav(sampleRate: 8000, seconds: 10),
                                        fileTypeHint: AVFileType.wav.rawValue)
        player = created
        return created
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default

        observerTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.resumeTask?.cancel()
                    self.resumeTask = nil
                    self.player?.pause()
                    self.active = false
                    self.sessionOwned = false
                    self.pausedReason = "音频中断已让出"
                case .ended:
                    self.scheduleResume(after: .milliseconds(1500))
                @unknown default:
                    break
                }
            }
        })

        observerTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let reasonRaw,
                      reasonRaw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                if self.active || self.sessionOwned {
                    self.active = false
                    self.scheduleResume(after: .milliseconds(500))
                }
            }
        })

        observerTokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.player = nil
                self.active = false
                self.sessionOwned = false
                self.scheduleResume(after: .milliseconds(500))
            }
        })

        observerTokens.append(center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onResumeCheck?()
            }
        })

        observerTokens.append(center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onResumeCheck?()
            }
        })
    }

    private func scheduleResume(after delay: Duration) {
        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.onResumeCheck?()
        }
    }

    private static func makeSilentWav(sampleRate: UInt32, seconds: UInt32) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataBytes = sampleRate * seconds * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize = 36 + dataBytes
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var data = Data(capacity: Int(44 + dataBytes))
        data.append(contentsOf: "RIFF".utf8)
        var le = chunkSize.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVEfmt ".utf8)
        var fmtSize = UInt32(16).littleEndian
        withUnsafeBytes(of: &fmtSize) { data.append(contentsOf: $0) }
        var audioFormat = UInt16(1).littleEndian
        withUnsafeBytes(of: &audioFormat) { data.append(contentsOf: $0) }
        var ch = channels.littleEndian
        withUnsafeBytes(of: &ch) { data.append(contentsOf: $0) }
        var sr = sampleRate.littleEndian
        withUnsafeBytes(of: &sr) { data.append(contentsOf: $0) }
        var br = byteRate.littleEndian
        withUnsafeBytes(of: &br) { data.append(contentsOf: $0) }
        var ba = blockAlign.littleEndian
        withUnsafeBytes(of: &ba) { data.append(contentsOf: $0) }
        var bps = bitsPerSample.littleEndian
        withUnsafeBytes(of: &bps) { data.append(contentsOf: $0) }
        data.append(contentsOf: "data".utf8)
        var dSize = dataBytes.littleEndian
        withUnsafeBytes(of: &dSize) { data.append(contentsOf: $0) }
        data.append(Data(count: Int(dataBytes)))
        return data
    }
}
#endif

extension Notification.Name {
    static let xmOwnProfileDidSync = Notification.Name("xm.ownProfileDidSync")
}
