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
            content.title = AppLanguage.text("小而美")
            content.body = AppLanguage.text("有一条新消息")
            if let badge { content.badge = NSNumber(value: badge) }
            if store.permitsForegroundChatSound(key) { content.sound = .default }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } else if let badge {
            center.setBadgeCount(badge) { _ in }
        }
    }
    #endif
}
