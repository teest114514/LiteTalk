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
    #if os(iOS)
    func canStartSystemPictureInPicture(for id: String) -> Bool {
        appInForeground && UIApplication.shared.isProtectedDataAvailable &&
            phase == .connected && receptionGeneration != 0 && callHasPicture && !callRemoteVideoPaused &&
            voiceDisplay?.id == id && voiceDisplay?.video == true && voiceDisplay?.phase == .ready &&
            voiceDisplay?.pendingInvite == nil && !syncing && activeScopedSends == 0 &&
            pictureInPictureCallID == nil && AVPictureInPictureController.isPictureInPictureSupported()
    }

    func startSystemPictureInPicture(for id: String, source: UIView?) {
        guard canStartSystemPictureInPicture(for: id),
              let source, let pip = CallPictureInPicture(callID: id, source: source) else { return }
        pictureInPictureCallID = id
        systemPictureInPicture = pip
        callActionNotice = nil
        let attempt = pip.attempt
        pip.begin { [weak self] reason in
            guard let self, self.systemPictureInPicture?.attempt == attempt else { return }
            self.systemPictureInPicture = nil
            self.pictureInPictureCallID = nil
            let background = self.backgroundPictureInPictureCallID == id
            if !background {
                if case .unavailable = reason, self.voiceDisplay?.id == id {
                    self.callActionNotice = AppLanguage.text("未能打开系统画中画，通话仍在应用内继续。")
                }
                return
            }
            if case .stopped(restoring: true) = reason, UIApplication.shared.isProtectedDataAvailable {
                // AVKit can finish stopping just before SwiftUI reports an active scene.
                self.pictureInPictureReturn = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.backgroundPictureInPictureCallID == id, !self.appInForeground else { return }
                    self.retire(as: .idle)
                }
            } else {
                self.retire(as: .idle)
            }
        }
    }

    func suspendForPictureInPicture() -> Bool {
        guard let pip = systemPictureInPicture, pip.hasSystemWindow, let call = voiceDisplay,
              call.id == pip.callID, call.video, call.phase == .ready,
              UIApplication.shared.isProtectedDataAvailable, let owner = link,
              owner.suspendForCallPictureInPicture(call.id, generation: receptionGeneration) else { return false }
        backgroundPictureInPictureCallID = call.id
        if cameraWanted && !cameraSupportsPictureInPicture { turnOffCamera(notice: nil) }
        stopForegroundReception(preservingCall: true)
        return true
    }

    func protectedDataWillLock() {
        cancelPairingIfActive()
        if isPhoneDirectSetup, phase == .connected {
            if passivePhoneReceive, backgroundKeepAliveEnabled, voiceDisplay == nil, parkedSessionLease == nil {
                lockedBackgroundHintOnly = true
                return
            }
            retire(as: .idle)
            return
        }
        if parkedSessionLease != nil || systemPictureInPicture != nil || backgroundPictureInPictureCallID != nil {
            retire(as: .idle)
        }
    }

    private func ownsCallMedia(_ owner: NativeLink, _ request: UUID, _ generation: UInt64, _ id: String) -> Bool {
        guard current(owner, request), phase == .connected, receptionGeneration == generation,
              voiceDisplay?.id == id, !Task.isCancelled else { return false }
        return appInForeground ||
            (backgroundPictureInPictureCallID == id && UIApplication.shared.isProtectedDataAvailable)
    }
    #endif
    var incomingCallNotice: ForegroundCallNotices.Notice? { callNotices.active }
    var incomingConference: ForegroundCallNotices.Conference? { callNotices.conference }

    func conferenceChat(_ notice: ForegroundCallNotices.Conference) -> Chat? {
        guard appInForeground, phase == .connected, notice == incomingConference,
              notice.deadline > .now else { return nil }
        return inbox?.knownGroupChat(notice.groupID)
    }

    func conferenceCallerName(_ notice: ForegroundCallNotices.Conference) -> String? {
        guard notice == incomingConference, let inbox, !inbox.isContactRemoved(notice.caller) else { return nil }
        return inbox.snapshot.directory?.contacts[notice.caller]?.displayName
    }

    func incomingCallName(_ notice: ForegroundCallNotices.Notice) -> String {
        guard notice == callNotices.active, let inbox, !inbox.isContactRemoved(notice.caller),
              let name = inbox.snapshot.directory?.contacts[notice.caller]?.displayName else { return AppLanguage.text("微信来电") }
        return name
    }

    func hideIncomingCallNotice(_ id: String) {
        guard callNotices.active?.id == id else { return }
        callNotices.hide(id: id)
        scheduleCallNoticeExpiry()
    }

    func hideConferenceNotice(_ notice: ForegroundCallNotices.Conference) {
        guard notice == incomingConference else { return }
        callNotices.hideConference(id: notice.id)
        scheduleCallNoticeExpiry()
    }


    #if os(iOS)
    func prepareCallMicrophone() async {
        guard voiceAnswerConfigured, voiceDisplay == nil else { return }
        callMicAllowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }

    func prepareCallCamera() async {
        guard voiceAnswerConfigured, voiceDisplay == nil else { return }
        callCameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
    }

    func voiceDialSelection(for chat: Chat, in store: DemoStore) -> VoiceDialSelection? {
        guard voiceAnswerConfigured, callMicAllowed, appInForeground, phase == .connected,
              voiceDisplay == nil, decliningCall == nil, incomingCallNotice == nil,
              inbox === store, !chat.group, !chat.isFileTransfer, chat.id.lowercased() != account.lowercased(),
              ContactRemarkSnapshot.validPeer(chat.id), !chat.id.contains("@"),
              store.snapshot.directory?.identities.contains(chat.id) == true,
              store.canMessageIdentity(chat.id) else { return nil }
        return .init(generation: lease, account: account, peer: chat.id, name: store.currentTitle(chat))
    }

    func dialVoice(_ selection: VoiceDialSelection, for chat: Chat, in store: DemoStore, video: Bool = false,
                   reviewedID: String? = nil, admit: @escaping () -> Bool = { true }) {
        guard let current = voiceDialSelection(for: chat, in: store),
              current.generation == selection.generation, current.account == selection.account, current.peer == selection.peer,
              AVAudioApplication.shared.recordPermission == .granted, let owner = link else { return }
        let id = reviewedID ?? VoiceDialSelection.operationID()
        launchVoice(id: id, name: current.name, outgoing: true, video: video, directPeer: selection.peer, owner: owner) { [weak self] in
            guard let self, self.inbox === store, selection.generation == self.lease,
                  selection.account == self.account, selection.peer == chat.id,
                  self.incomingCallNotice == nil,
                  store.snapshot.directory?.identities.contains(selection.peer) == true,
                  store.canMessageIdentity(selection.peer), admit() else { return nil }
            return ["action":"dial_voice_call", "peer":selection.peer, "confirmed_peer":chat.id, "video":video]
        }
    }

    func answerIncomingVoice(_ call: ForegroundCallNotices.Notice, admit: @escaping () -> Bool = { true }) {
        guard voiceAnswerConfigured, callMicAllowed, AVAudioApplication.shared.recordPermission == .granted,
              call == callNotices.active, call.canAnswer, call.deadline > .now,
              voiceDisplay == nil, decliningCall == nil, let owner = link else { return }
        launchVoice(id: call.id, name: incomingCallName(call), outgoing: false, video: call.video, directPeer: call.caller, owner: owner) { [weak self] in
            guard let self, self.callNotices.active == call, call.deadline > .now, admit() else { return nil }
            return ["action":"answer_call", "caller":call.caller, "video":call.video]
        }
    }

    func canJoinConference(_ invite: ForegroundCallNotices.Conference) -> Bool {
        invite.canJoin && voiceAnswerConfigured && callMicAllowed && voiceDisplay == nil &&
            decliningCall == nil && incomingCallNotice == nil && conferenceChat(invite) != nil
    }

    func canStartGroupVoice(_ chat: Chat, in store: DemoStore) -> Bool {
        voiceAnswerConfigured && callMicAllowed && voiceDisplay == nil && decliningCall == nil &&
            incomingCallNotice == nil && !hasGroupVoiceInvitation(chat.id) && groupVoiceTarget(chat, in: store)
    }

    private func hasGroupVoiceInvitation(_ id: String) -> Bool {
        callNotices.conferences.contains { $0.groupID == id && $0.deadline > .now }
    }

    private func groupVoiceTarget(_ chat: Chat, in store: DemoStore) -> Bool {
        appInForeground && phase == .connected && inbox === store && chat.group &&
            chat.id.utf8.count <= 128 && store.knownGroupChat(chat.id) != nil
    }

    var groupVoiceInviteChat: Chat? {
        guard let call = voiceDisplay, call.phase == .ready, call.pendingInvite == nil, !call.invitationsHeld,
              let id = call.conferenceGroup, let inbox, let chat = inbox.knownGroupChat(id),
              groupVoiceTarget(chat, in: inbox) else { return nil }
        return chat
    }

    func groupVoiceCandidates(for chat: Chat, in store: DemoStore, callID: String? = nil) -> [GroupMember] {
        guard groupVoiceTarget(chat, in: store) else { return [] }
        let exclude = callID != nil && voiceDisplay?.id == callID ? voiceDisplay?.invitedMembers ?? [] : []
        return GroupVoiceSelection.candidates(in: store.roster(for: chat.id), group: chat.id, account: account)
            .filter { !exclude.contains($0.id.lowercased()) }
    }

    func canPickGroupVoice(_ chat: Chat, in store: DemoStore, callID: String?) -> Bool {
        if let callID {
            return voiceDisplay?.id == callID && inbox === store && groupVoiceInviteChat?.id == chat.id
        }
        return canStartGroupVoice(chat, in: store)
    }

    func groupVoiceSelection(_ ids: Set<String>, for chat: Chat, in store: DemoStore, callID: String? = nil) -> GroupVoiceSelection? {
        guard canPickGroupVoice(chat, in: store, callID: callID),
              let members = GroupVoiceSelection.selected(ids, from: groupVoiceCandidates(for: chat, in: store, callID: callID)) else { return nil }
        return .init(generation: lease, account: account, group: chat.id, name: store.currentTitle(chat), members: members, callID: callID)
    }

    func startGroupVoice(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore, video: Bool = false,
                         reviewedID: String? = nil, admit: @escaping () -> Bool = { true }) {
        let ids = Set(confirmed.members.map(\.id))
        guard groupVoiceSelection(ids, for: chat, in: store) == confirmed,
              AVAudioApplication.shared.recordPermission == .granted, let owner = link else { return }
        launchVoice(id: reviewedID ?? VoiceDialSelection.operationID(), name: confirmed.name, outgoing: true,
                    video: video, conferenceGroup: confirmed.group,
                    initialInvitees: Set(ids.map { $0.lowercased() }), owner: owner) { [weak self] in
            guard let self, self.groupVoiceTarget(chat, in: store),
                  self.lease == confirmed.generation, self.account == confirmed.account,
                  chat.id == confirmed.group, store.currentTitle(chat) == confirmed.name,
                  self.incomingCallNotice == nil, !self.hasGroupVoiceInvitation(chat.id),
                  GroupVoiceSelection.selected(ids, from: self.groupVoiceCandidates(for: chat, in: store)) == confirmed.members,
                  admit()
            else { return nil }
            return ["action":"create_conference", "group":confirmed.group, "invitees":confirmed.members.map(\.id), "video":video]
        }
    }

    func inviteGroupVoiceMembers(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore) async {
        _ = await submitGroupVoiceInvitation(confirmed, for: chat, in: store, reviewedID: nil, admit: { true })
    }

    private func submitGroupVoiceInvitation(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore,
                                            reviewedID: String?, admit: () -> Bool) async -> Bool {
        guard let callID = confirmed.callID, let owner = link else { return false }
        let request = lease, generation = receptionGeneration
        let members = confirmed.members.map(\.id)
        await yieldAutomaticMedia()
        guard receiving(owner, request, generation),
              groupVoiceSelection(Set(members), for: chat, in: store, callID: callID) == confirmed, admit()
        else { return false }
        let id = reviewedID ?? VoiceDialSelection.operationID()
        guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) else { return false }
        do {
            guard try callActionJournal().reserve(id, now: now) else { return false }
        } catch {
            callActionNotice = AppLanguage.text("无法保存本机确认，未提交邀请。")
            return false
        }
        voiceDisplay?.pendingInvite = id
        voiceDisplay?.pendingInviteDeadline = .now.advanced(by: .seconds(45))
        callActionNotice = nil
        let reply = try? await owner.call(["action":"invite_conference_members", "generation":generation,
            "account":confirmed.account, "id":id, "call_id":callID, "group":confirmed.group,
            "invitees":members, "created_at":now])
        guard receiving(owner, request, generation), voiceDisplay?.id == callID else { return true }
        if reply?.kind == "conference_invite_not_submitted", voiceDisplay?.pendingInvite == id {
            voiceDisplay?.pendingInvite = nil
            voiceDisplay?.pendingInviteDeadline = nil
            callActionNotice = AppLanguage.text("未提交群通话邀请。")
        } else {
            // If the immediate reply was lost, only a receipt from this call
            // can settle the operation. Never send it again.
            voiceDisplay?.invitedMembers.formUnion(members.map { $0.lowercased() })
        }
        return true
    }

    func joinConference(_ invite: ForegroundCallNotices.Conference, video: Bool = false, admit: @escaping () -> Bool = { true }) {
        guard canJoinConference(invite), AVAudioApplication.shared.recordPermission == .granted,
              let chat = conferenceChat(invite), let inbox, let owner = link else { return }
        let name = inbox.currentTitle(chat)
        launchVoice(id: invite.id, name: name, outgoing: false, video: video, conferenceGroup: chat.id, owner: owner) { [weak self] in
            guard let self, self.inbox === inbox, self.incomingCallNotice == nil,
                  let current = self.conferenceChat(invite), current.id == chat.id,
                  inbox.currentTitle(current) == name, admit() else { return nil }
            return ["action":"join_conference", "group":chat.id, "caller":invite.caller, "video":video]
        }
    }

    private func launchVoice(id: String, name: String, outgoing: Bool, video: Bool, directPeer: String? = nil, conferenceGroup: String? = nil,
                             initialInvitees: Set<String> = [], owner: NativeLink,
                             prepare: @escaping @MainActor () -> [String: Any]?) {
        let generation = receptionGeneration, request = lease
        guard receiving(owner, request, generation) else { return }
        stopForegroundRinging()
        voiceDisplay = .init(id: id, name: name, outgoing: outgoing, video: video, directPeer: directPeer,
                             conferenceGroup: conferenceGroup, invitedMembers: initialInvitees)
        callActionNotice = nil
        voiceTask = Task { @MainActor [weak self, owner] in
            guard let self else { return }
            defer {
                if self.lease == request && self.receptionGeneration == generation {
                    self.voiceAudio.stop()
                    self.stopCallVideo()
                    self.voiceDisplay = nil
                    self.voiceTask = nil
                    self.mediaCallStateChanged()
                    if self.backgroundPictureInPictureCallID == id && !self.appInForeground {
                        self.retire(as: .idle)
                    }
                }
            }
            await self.yieldAutomaticMedia()
            guard self.receiving(owner, request, generation), self.voiceDisplay?.phase == .connecting,
                  AVAudioApplication.shared.recordPermission == .granted else { return }
            guard var input = prepare() else {
                self.callActionNotice = VoiceCallReceipt.Phase.notSubmitted.title + " [CALL-SELECTION]"
                return
            }
            do {
                let journal = try self.callActionJournal()
                guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)),
                      try journal.reserve(id, now: now, trackOutcome: true) else {
                    self.callActionNotice = AppLanguage.text("本次通话暂不可处理，不会重复提交。")
                    return
                }
                if outgoing { input["created_at"] = now }
            } catch {
                self.callActionNotice = AppLanguage.text("无法保存本机确认，未提交通话请求。")
                return
            }
            if conferenceGroup != nil {
                if let notice = self.incomingConference, notice.id == id { self.hideConferenceNotice(notice) }
            } else if !outgoing { self.hideIncomingCallNotice(id) }
            input["id"] = id
            input["account"] = self.account
            input["generation"] = generation
            await self.runVoiceCall(id, input: input, owner: owner, request: request, generation: generation)
        }
    }

    private func runVoiceCall(_ id: String, input: [String: Any], owner: NativeLink, request: UUID,
                              generation: UInt64) async {
        let initial = try? await owner.call(input)
        guard receiving(owner, request, generation) else { return }
        guard initial?.kind == "voice_call", let receipt = initial?.voiceCall, receipt.id == id else {
            recordCallOutcome(.unconfirmed, id: id)
            callActionNotice = VoiceCallReceipt.Phase.unconfirmed.title
            await requestCallEnd(id, owner: owner, generation: generation)
            return
        }
        if receipt.phase.terminal {
            observeTerminalReceipt(receipt.terminalReceipt, id: id)
            recordCallPhase(receipt.phase, id: id)
            callActionNotice = (receipt.terminalReceipt?.title ?? receipt.phase.title) + (receipt.diagnostic.map { " [\($0)]" } ?? "")
            return
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(65 * 60))
        while ownsCallMedia(owner, request, generation, id), ContinuousClock.now < limit {
            let state = try? await owner.call(["action":"voice_call_state", "generation":generation, "id":id])
            guard ownsCallMedia(owner, request, generation, id) else { return }
            if state?.error == "busy" {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                continue
            }
            guard state?.kind == "voice_call", let reply = state?.voiceCall, reply.id == id else {
                recordCallOutcome(.unconfirmed, id: id)
                callActionNotice = VoiceCallReceipt.Phase.unconfirmed.title
                break
            }
            observeTerminalReceipt(reply.terminalReceipt, id: id)
            var inviteNotice: String?
            if let result = reply.inviteResult, result.id == voiceDisplay?.pendingInvite {
                voiceDisplay?.pendingInvite = nil
                voiceDisplay?.pendingInviteDeadline = nil
                switch result.status {
                case .reported:
                    inviteNotice = result.summary.map { AppLanguage.text("call.invite.result", defaultValue: "邀请结果：\($0.text)") }
                case .notSubmitted: inviteNotice = AppLanguage.text("邀请未提交，群成员或通话状态已变化。")
                case .unconfirmed:
                    voiceDisplay?.invitationsHeld = true
                    inviteNotice = AppLanguage.text("邀请结果未确认，本次通话不会再次发送邀请。")
                }
                callActionNotice = inviteNotice
            } else if let deadline = voiceDisplay?.pendingInviteDeadline, deadline <= .now {
                voiceDisplay?.pendingInvite = nil
                voiceDisplay?.pendingInviteDeadline = nil
                voiceDisplay?.invitationsHeld = true
                callActionNotice = AppLanguage.text("邀请结果未确认，本次通话不会再次发送邀请。")
            }
            if reply.phase.terminal {
                recordCallPhase(reply.phase, id: id)
                let group = voiceDisplay?.conference == true
                let status = group && reply.phase == .noAnswer ? AppLanguage.text("没有成员加入，群通话已结束。") : reply.phase.title
                if voiceDisplay?.pendingInvite != nil { inviteNotice = AppLanguage.text("最后一批邀请未确认。") }
                let terminalText = reply.terminalReceipt?.title
                let primary = reply.phase == .ended || reply.phase == .unconfirmed ? (terminalText ?? status) : status
                let peerText = reply.peerOutcome?.title
                callActionNotice = [peerText == primary ? nil : peerText, primary, terminalText == primary ? nil : terminalText,
                    reply.diagnostic.map { "[\($0)]" }, reply.invitationSummary?.text, inviteNotice]
                    .compactMap { $0 }.joined(separator: " ")
                return
            }
            voiceDisplay?.invitationSummary = reply.invitationSummary
            if voiceDisplay?.roster != reply.roster {
                voiceDisplay?.roster = reply.roster
            }
            let phase = voiceDisplay?.phase
            if reply.phase == .ready, phase == .connecting || phase == .ringing {
                let port = await owner.takeCallAudio(id, generation: generation)
                guard receiving(owner, request, generation), voiceDisplay?.phase != .ending else {
                    port?.stop()
                    continue
                }
                do {
                    guard let port else { throw CallAudioIssue.unavailable }
                    backgroundAudioKeepAlive.stop()
                    try voiceAudio.startDuplex(using: port)
                    voiceDisplay?.phase = .ready
                    if voiceDisplay?.video == true {
                        if let group = voiceDisplay?.conferenceGroup {
                            await startConferenceVideo(id: id, group: group, owner: owner, request: request, generation: generation)
                        } else {
                            await startCallVideo(id: id, owner: owner, request: request, generation: generation)
                        }
                    }
                } catch {
                    port?.stop()
                    callActionNotice = AppLanguage.text("无法开启本机通话音频，正在结束通话。")
                    break
                }
            } else if reply.phase == .ringing, phase == .connecting {
                voiceDisplay?.phase = .ringing
            } else if reply.phase == .connecting, phase == .ringing {
                voiceDisplay?.phase = .connecting
            } else if reply.phase == .ending {
                voiceAudio.stop()
                stopCallVideo()
                voiceDisplay?.phase = .ending
            }
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
        }
        if ownsCallMedia(owner, request, generation, id) {
            voiceAudio.stop()
            stopCallVideo()
            await requestCallEnd(id, owner: owner, generation: generation)
        }
    }

    func endIncomingVoice() {
        guard let call = voiceDisplay, call.phase != .ending, let owner = link else { return }
        if !appInForeground, backgroundPictureInPictureCallID == call.id {
            // The system may suspend immediately after the window goes away.
            observeTerminalReceipt(.endRequested, id: call.id)
            // Stop local capture and revoke the owner now, not after a reply.
            retire(as: .idle)
            return
        }
        markVoiceEnding()
        let generation = receptionGeneration
        Task { await requestCallEnd(call.id, owner: owner, generation: generation) }
    }

    private func requestCallEnd(_ id: String, owner: NativeLink, generation: UInt64) async {
        guard link === owner, receptionGeneration == generation,
              voiceDisplay?.id == id, voiceDisplay?.endRequested == false else { return }
        voiceDisplay?.endRequested = true
        observeTerminalReceipt(.endRequested, id: id)
        let reply = try? await owner.call(["action":"end_voice_call", "generation":generation, "id":id])
        guard link === owner, receptionGeneration == generation, voiceDisplay?.id == id,
              reply?.kind == "voice_call", let receipt = reply?.voiceCall, receipt.id == id else { return }
        observeTerminalReceipt(receipt.terminalReceipt, id: id)
        if receipt.phase.terminal { recordCallPhase(receipt.phase, id: id) }
    }

    private func markVoiceEnding() {
        voiceAudio.stop()
        stopCallVideo()
        voiceDisplay?.phase = .ending
    }

    func toggleVoiceMute() {
        guard let call = voiceDisplay, call.phase == .ready,
              voiceAudio.mute(!call.muted) else { return }
        let muted = !call.muted
        voiceDisplay?.muted = muted
        if !call.conference { cameraPort?.updateMic(!muted) }
    }

    func toggleCallPlayback(for id: String) {
        guard let call = voiceDisplay, call.id == id, call.phase == .ready,
              appInForeground, voiceAudio.mutePlayback(!call.playbackMuted) else { return }
        voiceDisplay?.playbackMuted.toggle()
    }

    func callMemberName(_ member: CallRosterSnapshot.Member, for call: VoiceCallDisplay) -> String {
        guard voiceDisplay?.id == call.id, let inbox, let group = call.conferenceGroup,
              !inbox.isContactRemoved(member.contactId) else { return AppLanguage.text("call.member.number", defaultValue: "成员 \(member.memberId)") }
        let name = inbox.roster(for: group)?.members.first {
            $0.id == member.contactId && $0.displayName != member.contactId
        }?.displayName ?? inbox.snapshot.directory?.contacts[member.contactId]?.displayName
        return name.flatMap { $0 == member.contactId ? nil : $0 } ?? AppLanguage.text("call.member.number", defaultValue: "成员 \(member.memberId)")
    }

    func toggleCallCamera() {
        guard let call = voiceDisplay, call.video, call.phase == .ready, appInForeground,
              let port = cameraPort, port.cameraCodec != nil else { return }
        if cameraWanted {
            turnOffCamera(notice: nil)
            return
        }
        guard callCameraAllowed, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            callActionNotice = AppLanguage.text("请先在授权连接页或系统设置允许使用镜头。")
            return
        }
        guard port.requestCamera(true, mic: !call.muted) else {
            callCameraStatus = .failed
            return
        }
        cameraWanted = true
        callCameraStatus = .waiting
        callActionNotice = nil
    }

    func callCameraInterrupted(_ session: AVCaptureSession?) {
        guard let session, session === callCamera?.session, cameraWanted else { return }
        turnOffCamera(notice: AppLanguage.text("摄像头已中断，已停止发送本机画面。"))
    }

    private func turnOffCamera(notice: String?) {
        // Revoke in Rust before awaiting the device or the SwitchAV reply.
        if cameraWanted {
            _ = cameraPort?.requestCamera(false, mic: voiceDisplay?.muted == false)
        }
        cameraWanted = false
        callCamera?.stop()
        callCamera = nil
        callCameraPreview = nil
        cameraGeneration = 0
        cameraSupportsPictureInPicture = false
        callCameraStatus = cameraPort?.cameraCodec == nil ? .unavailable : .off
        if let notice { callActionNotice = notice }
    }

    private func observeCamera(_ port: CallVideoPort, id: String, owner: NativeLink,
                               request: UUID, foreground: UInt64) {
        callCamera?.reportIfDue()
        let status = port.cameraStatus
        if status == 0 {
            if cameraWanted || callCamera != nil {
                cameraWanted = false // the relay gate has already revoked it
                turnOffCamera(notice: AppLanguage.text("视频能力已变化，本机画面已停止。"))
            }
            if callCameraStatus != .unavailable { callCameraStatus = .unavailable }
            return
        }
        if status == 4 {
            if callCameraStatus != .failed {
                cameraWanted = false
                turnOffCamera(notice: AppLanguage.text("镜头状态未获确认，本机画面已停止。"))
                callCameraStatus = .failed
            }
            return
        }
        guard cameraWanted, status == 3, callCamera == nil, let codec = port.cameraCodec else { return }
        let generation = port.cameraGeneration
        guard generation != 0 else { return }
        let capture = CallCameraCapture(port: port, generation: generation, codec: codec, ready: { [weak self] supportsPictureInPicture, preview in
            Task { @MainActor in
                guard let self, self.ownsCallMedia(owner, request, foreground, id),
                      self.cameraGeneration == generation, self.voiceDisplay?.id == id else { return }
                self.callCameraPreview = preview
                self.cameraSupportsPictureInPicture = supportsPictureInPicture
                self.callCameraStatus = .on
            }
        }) { [weak self] in
            Task { @MainActor in
                guard let self, self.ownsCallMedia(owner, request, foreground, id),
                      self.cameraGeneration == generation, self.voiceDisplay?.id == id else { return }
                self.turnOffCamera(notice: AppLanguage.text("本机镜头无法启动或编码，未继续发送。"))
                self.callCameraStatus = .failed
            }
        }
        cameraGeneration = generation
        callCamera = capture
        capture.start()
    }

    func videoDiagnostic(for id: String) -> CallVideoDiagnostic? {
        guard appInForeground, canAccessPairingData, phase == .connected,
              let call = voiceDisplay, call.id == id, call.phase == .ready, call.video else { return nil }
        return .init(camera: callCameraStatus, uplink: callCamera?.diagnosticSnapshot(),
                     downlink: callVideoReceiver?.diagnostic, downlinkIsSelectedGroupStream: call.conference)
    }

    func canToggleRemoteVideo(for id: String) -> Bool {
        guard appInForeground, canAccessPairingData, phase == .connected, receptionGeneration != 0,
              let call = voiceDisplay, call.id == id, call.phase == .ready, call.video,
              pictureInPictureCallID == nil else { return false }
        if call.conference { return conferenceVideoFocus != nil }
        return cameraPort?.active == true && callVideoReceiver != nil
    }

    func toggleRemoteVideo(for id: String) {
        guard canToggleRemoteVideo(for: id) else { return }
        let pause = !callRemoteVideoPaused
        if voiceDisplay?.conference == true {
            callDownlinkRevision &+= 1
            callRemoteVideoPaused = pause
            clearCallVideoSurface()
            return
        }
        guard let port = cameraPort, let receiver = callVideoReceiver else { return }
        guard port.setWatching(!pause) else { return }
        callDownlinkRevision &+= 1
        callRemoteVideoPaused = pause
        receiver.clear()
        callHasPicture = false
        callVideoRotated = false
    }

    private func startCallVideo(id: String, owner: NativeLink, request: UUID, generation: UInt64) async {
        let port = await owner.takeCallVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready,
              voiceDisplay?.video == true else { return }
        guard let port else { return }
        let receiver = CallVideoReceiver()
        callVideoReceiver = receiver
        cameraPort = port
        callCameraStatus = port.cameraCodec == nil ? .unavailable : .off
        videoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.ownsCallMedia(owner, request, generation, id), self.voiceDisplay?.phase == .ready,
                  self.voiceDisplay?.id == id, self.callVideoReceiver === receiver {
                self.observeCamera(port, id: id, owner: owner, request: request, foreground: generation)
                if !self.callRemoteVideoPaused { self.refreshCallVideoIfNeeded(port) }
                for _ in 0..<3 {
                    guard !self.callRemoteVideoPaused,
                          self.appInForeground || self.systemPictureInPicture != nil else { break }
                    guard let frame = port.next() else { break }
                    let downlinkRevision = self.callDownlinkRevision
                    do {
                        try await receiver.render(frame, inline: self.appInForeground, pictureInPicture: self.systemPictureInPicture) {
                            self.ownsCallMedia(owner, request, generation, id) && self.callVideoReceiver === receiver &&
                                self.voiceDisplay?.phase == .ready && self.voiceDisplay?.id == id &&
                                !self.callRemoteVideoPaused && self.callDownlinkRevision == downlinkRevision
                        }
                        if !self.callHasPicture { self.callHasPicture = true }
                        // Only wire orientation 1's documented CW quarter-turn.
                        let rotated = frame.orientation == 1
                        if self.callVideoRotated != rotated { self.callVideoRotated = rotated }
                    } catch is CancellationError {
                        if Task.isCancelled { return }
                        break
                    } catch {
                        receiver.recordRejection()
                        receiver.clear()
                        self.systemPictureInPicture?.clearVideo(requestKeyframe: false)
                        self.callHasPicture = false
                        port.resync()
                        break
                    }
                }
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            }
        }
    }

    func focusConferenceVideo(_ ticket: UInt32) {
        guard voiceDisplay?.phase == .ready, voiceDisplay?.conference == true,
              conferenceVideoChoices.contains(where: { $0.id == ticket }),
              conferenceVideoFocus != ticket else { return }
        conferenceVideoFocus = ticket
        callDownlinkRevision &+= 1
        clearCallVideoSurface()
    }

    private func startConferenceVideo(id: String, group: String, owner: NativeLink, request: UUID, generation: UInt64) async {
        let grid = await owner.takeConferenceVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready else { return }
        let send = await owner.takeCallVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready else { return }
        conferenceVideoUnavailable = grid == nil
        cameraPort = send
        callCameraStatus = send?.cameraCodec == nil ? .unavailable : .off
        videoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var tickets: [UInt32] = []
            var identities: [UInt32: String] = [:]
            var watched: UInt32?
            var selected: UInt32?
            var port: CallVideoPort?
            defer { _ = grid?.watch(nil) }
            while self.ownsCallMedia(owner, request, generation, id), self.voiceDisplay?.id == id,
                  self.voiceDisplay?.phase == .ready {
                if let send { self.observeCamera(send, id: id, owner: owner, request: request, foreground: generation) }
                let latest = grid?.tickets() ?? []
                let failed = grid?.failed ?? true
                if self.conferenceVideoUnavailable != failed { self.conferenceVideoUnavailable = failed }
                if latest != tickets {
                    tickets = latest
                    let previous = self.conferenceVideoFocus.flatMap { identities[$0] }
                    identities.removeAll(keepingCapacity: true)
                    let names = self.inbox?.roster(for: group)?.members
                    self.conferenceVideoChoices = latest.enumerated().compactMap { offset, ticket in
                        guard let identity = grid?.identity(ticket) else { return nil }
                        identities[ticket] = identity
                        let name = names?.first(where: { $0.id == identity && $0.displayName != identity })?.displayName
                            ?? self.inbox?.snapshot.directory?.contacts[identity]?.displayName
                        let label = name.flatMap { $0 == identity ? nil : $0 } ?? AppLanguage.text("call.member.number", defaultValue: "成员 \(offset + 1)")
                        return .init(id: ticket, name: label)
                    }
                    if self.conferenceVideoFocus.flatMap({ identities[$0] }) == nil {
                        self.conferenceVideoFocus = self.conferenceVideoChoices.first {
                            previous != nil && identities[$0.id] == previous
                        }?.id ?? self.conferenceVideoChoices.first?.id
                    }
                }
                let target = !self.callRemoteVideoPaused && (self.appInForeground || self.systemPictureInPicture != nil)
                    ? self.conferenceVideoFocus : nil
                if target != watched, grid?.watch(target) == true { watched = target }
                if selected != target || port?.active == false {
                    selected = target
                    port = nil
                    self.clearCallVideoSurface()
                }
                if port == nil, let selected, let ready = grid?.track(selected) {
                    port = ready
                    self.callVideoReceiver = CallVideoReceiver()
                }
                if let selected, let port, let receiver = self.callVideoReceiver {
                    self.refreshCallVideoIfNeeded(port)
                    for _ in 0..<3 {
                        guard !self.callRemoteVideoPaused,
                              self.appInForeground || self.systemPictureInPicture != nil else { break }
                        guard let frame = port.next() else { break }
                        let downlinkRevision = self.callDownlinkRevision
                        do {
                            try await receiver.render(frame, inline: self.appInForeground, pictureInPicture: self.systemPictureInPicture) {
                                port.active && self.ownsCallMedia(owner, request, generation, id) &&
                                    self.voiceDisplay?.id == id && self.voiceDisplay?.phase == .ready &&
                                    !self.callRemoteVideoPaused && self.callDownlinkRevision == downlinkRevision &&
                                    self.conferenceVideoFocus == selected && self.callVideoReceiver === receiver
                            }
                            if !self.callHasPicture { self.callHasPicture = true }
                            if self.callVideoRotated != (frame.orientation == 1) {
                                self.callVideoRotated = frame.orientation == 1
                            }
                        } catch is CancellationError {
                            if Task.isCancelled { return }
                            break
                        } catch {
                            receiver.recordRejection()
                            receiver.clear()
                            self.systemPictureInPicture?.clearVideo(requestKeyframe: false)
                            self.callHasPicture = false
                            port.resync()
                            break
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            }
        }
    }

    private func clearCallVideoSurface() {
        callVideoReceiver?.clear()
        systemPictureInPicture?.clearVideo()
        callVideoReceiver = nil
        callHasPicture = false
        callVideoRotated = false
    }

    private func refreshCallVideoIfNeeded(_ port: CallVideoPort) {
        let pipNeedsKeyframe = systemPictureInPicture?.takeKeyframeRequest() == true
        if resumeInlineVideo {
            resumeInlineVideo = false
            port.resync()
        } else if pipNeedsKeyframe {
            port.requestKeyframe()
        }
    }

    func stopCallVideo() {
        let pip = systemPictureInPicture
        systemPictureInPicture = nil
        pictureInPictureCallID = nil
        resumeInlineVideo = false
        pip?.invalidate()
        turnOffCamera(notice: nil)
        cameraPort = nil
        callCameraStatus = .unavailable
        videoTask?.cancel()
        videoTask = nil
        callRemoteVideoPaused = false
        callDownlinkRevision &+= 1
        clearCallVideoSurface()
        conferenceVideoChoices = []
        conferenceVideoFocus = nil
        conferenceVideoUnavailable = false
    }
    #endif

    func reportInterruptedCallIfNeeded() {
        guard !reportedCallRecovery, voiceDisplay == nil,
              let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)),
              (try? callActionJournal().hasUnconfirmed(now: now)) == true else { return }
        reportedCallRecovery = true
        let step = try? callActionJournal().interruptedTerminal(now: now)
        callActionNotice = step?.title ?? AppLanguage.text("有一通本机通话的结果未确认，不会自动重试。")
    }

    private func recordTerminalReceipt(_ receipt: CallTerminalReceipt, id: String) {
        guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) else { return }
        try? callActionJournal().recordTerminal(receipt, for: id, now: now)
    }

    private func observeTerminalReceipt(_ receipt: CallTerminalReceipt?, id: String) {
        guard let receipt, receipt.valid, voiceDisplay?.id == id,
              voiceDisplay?.terminalReceipt != receipt else { return }
        voiceDisplay?.terminalReceipt = receipt
        recordTerminalReceipt(receipt, id: id)
    }

    private func recordCallOutcome(_ result: CallDeclineJournal.Result, id: String) {
        guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) else { return }
        // A failed update leaves the on-disk pending fence intact.
        try? callActionJournal().record(result, for: id, now: now)
    }

    private func recordCallPhase(_ phase: VoiceCallReceipt.Phase, id: String) {
        guard phase.terminal else { return }
        let result: CallDeclineJournal.Result = switch phase {
        case .notSubmitted: .notSubmitted
        case .unconfirmed: .unconfirmed
        default: .settled
        }
        recordCallOutcome(result, id: id)
    }

    private func callActionJournal() throws -> CallDeclineJournal {
        let database = try SQLiteInbox.appSupport(for: account)
        let path = database.legacy.url.deletingPathExtension().appendingPathExtension("call-actions-v1.json")
        return .init(account: account, disk: DiskInbox(url: path), database: database)
    }

    func declineIncomingCall(_ confirmed: ForegroundCallNotices.Notice) async {
        _ = await declineIncomingCall(confirmed, admit: { true })
    }

    private func declineIncomingCall(_ confirmed: ForegroundCallNotices.Notice, admit: () -> Bool) async -> CallDeclineOutcome {
        guard confirmed == callNotices.active, confirmed.canDecline, installation != nil,
              confirmed.deadline > .now, decliningCall == nil, let owner = link else { return .notSubmitted }
        let request = lease
        let generation = receptionGeneration
        guard receiving(owner, request, generation) else { return .notSubmitted }
        decliningCall = confirmed.id
        callActionNotice = nil
        defer {
            if request == lease && receptionGeneration == generation {
                decliningCall = nil
                mediaCallStateChanged()
            }
        }
        await yieldAutomaticMedia()
        guard receiving(owner, request, generation), confirmed == callNotices.active,
              confirmed.deadline > .now, !Task.isCancelled else { return .notSubmitted }
        guard !syncing, activeScopedSends == 0, !updatingContactChanges else {
            callActionNotice = AppLanguage.text("会话正在同步，未提交拒接。")
            return .notSubmitted
        }
        guard admit() else { return .notSubmitted }
        do {
            let journal = try callActionJournal()
            guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)),
                  try journal.reserve(confirmed.id, now: now, trackOutcome: true) else {
                hideIncomingCallNotice(confirmed.id)
                callActionNotice = AppLanguage.text("这通邀请已处理或暂不可处理，不会重复提交。")
                return .notSubmitted
            }
        } catch {
            callActionNotice = AppLanguage.text("无法保存本机确认，未提交拒接。")
            return .notSubmitted
        }
        recordTerminalReceipt(.init(action: .reject, evidence: .requested), id: confirmed.id)
        hideIncomingCallNotice(confirmed.id)
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let reply = try? await owner.call([
            "action":"decline_call", "generation": generation,
            "account":account, "id":confirmed.id, "caller":confirmed.caller, "video":confirmed.video
        ])
        if reply?.kind == "decline_call", let receipt = reply?.callDecline,
           receipt.account == account, receipt.id == confirmed.id, receipt.caller == confirmed.caller,
           (receipt.video ?? false) == confirmed.video {
            if receiving(owner, request, generation) {
                let outcome: CallDeclineJournal.Result = switch receipt.outcome {
                case .declined, .ended: .settled
                case .notSubmitted: .notSubmitted
                case .unconfirmed: .unconfirmed
                }
                let evidence: CallTerminalReceipt.Evidence? = switch receipt.outcome {
                case .declined: .confirmed
                case .ended, .notSubmitted: .notSubmitted
                case .unconfirmed: .unconfirmed
                }
                if let evidence { recordTerminalReceipt(.init(action: .reject, evidence: evidence), id: confirmed.id) }
                recordCallOutcome(outcome, id: confirmed.id)
                callActionNotice = receipt.outcome.title
            }
            return receipt.outcome
        } else {
            if receiving(owner, request, generation) {
                recordCallOutcome(.unconfirmed, id: confirmed.id)
                callActionNotice = CallDeclineOutcome.unconfirmed.title
            }
            return .unconfirmed
        }
    }
}
