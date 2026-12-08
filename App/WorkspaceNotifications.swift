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
    func applyIncomingCallEvents(_ events: [ForegroundCallEvent]) {
        guard !events.isEmpty else { return }
        let now = ContinuousClock.now
        let ringtone = callNotices.apply(events, wall: Date(), at: now)
        scheduleCallNoticeExpiry()
        #if os(iOS)
        if let ringtone { startForegroundRinging(ringtone) }
        #endif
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
    private func permitsForegroundRinging(_ ringtone: ForegroundCallNotices.Ringtone) -> Bool {
        appInForeground && phase == .connected && UIApplication.shared.applicationState == .active &&
            UIApplication.shared.isProtectedDataAvailable && voiceDisplay == nil && decliningCall == nil &&
            inbox?.permitsForegroundCallSound(ringtone) == true
    }

    private func startForegroundRinging(_ ringtone: ForegroundCallNotices.Ringtone) {
        guard foregroundRinging == nil, permitsForegroundRinging(ringtone),
              let sound = ForegroundNoticeSound.incomingCall, foregroundCallSoundPacer.take(ringtone) else { return }
        let generation = receptionGeneration
        foregroundRinging = (ringtone, Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.foregroundRinging = nil } }
            var cadence = ForegroundCallRingCadence(ringtone)
            while !Task.isCancelled {
                guard self?.receptionGeneration == generation,
                      cadence.takePulse(presented: self?.callNotices.presentedRingtone,
                                        allowed: self?.permitsForegroundRinging(ringtone) == true, at: .now)
                else { return }
                sound.playRingPulse()
                do { try await Task.sleep(until: cadence.nextPulse, clock: .continuous) } catch { return }
            }
        })
    }

    func stopForegroundRinging() {
        foregroundRinging?.task.cancel()
        foregroundRinging = nil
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
                    content.body = AppLanguage.text("发来一条新消息")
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
    private var observerTokens: [NSObjectProtocol] = []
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
