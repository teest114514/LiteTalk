import Foundation

private final class CallNoticeDisk: InboxPersistence {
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
private enum CallNoticeChecks {
    static func main() async throws {
        let start = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 100.5)
        let id = String(repeating: "1", count: 64)
        let videoID = String(repeating: "2", count: 64)
        let voice = ForegroundCallEvent(id: id, expiresAt: 130, kind: .voice, caller: "peer")
        let video = ForegroundCallEvent(id: videoID, expiresAt: 129, kind: .video, caller: "other")
        let cancel = ForegroundCallEvent(id: id, expiresAt: 130, kind: .cancelled, caller: nil)
        let foreignCancel = ForegroundCallEvent(id: videoID, expiresAt: 130, kind: .cancelled, caller: nil)

        var notices = ForegroundCallNotices()
        notices.apply([voice, foreignCancel, video], wall: wall, at: start)
        precondition(notices.active?.id == id && notices.active?.video == false)
        precondition(notices.active?.deadline == start.advanced(by: .seconds(29.5)))
        notices.apply([cancel, voice, video], wall: wall, at: start)
        precondition(notices.active == nil, "cancelled or replayed controls must not appear")

        notices = .init()
        notices.apply([video, voice], wall: wall, at: start)
        precondition(notices.active?.id == videoID && notices.active?.video == true)
        notices.hide(id: id)
        precondition(notices.active?.id == videoID, "a stale close targets only its own banner")
        notices.hide(id: videoID)
        notices.apply([video, voice], wall: wall, at: start)
        precondition(notices.active == nil, "hidden and coalesced controls must not reappear")

        notices = .init()
        notices.apply([voice], wall: wall, at: start)
        notices.expire(at: start.advanced(by: .seconds(29)))
        precondition(notices.active != nil)
        notices.expire(at: start.advanced(by: .seconds(30)))
        precondition(notices.active == nil)
        let invalid = ForegroundCallEvent(id: id, expiresAt: 200, kind: .voice, caller: "peer")
        notices.apply([invalid], wall: wall, at: start)
        precondition(notices.active == nil)

        let disk = CallNoticeDisk()
        let inbox = DemoStore(liveAccount: "isolated", disk: disk)
        let page = SyncPage(cursor: [1], hasMore: false, messages: [], deferred: [], callEvents: [voice])
        var published = 0
        disk.failWrites = true
        await inbox.refreshLive(authorized: { true }, didCommit: { published += 1 }) { _ in page }
        precondition(published == 0 && inbox.snapshot.cursor.isEmpty)
        disk.failWrites = false
        var permitted = true
        await inbox.refreshLive(authorized: { permitted }, didCommit: { published += 1 }) { _ in
            permitted = false
            return page
        }
        precondition(published == 0 && inbox.snapshot.cursor.isEmpty)
        await inbox.refreshLive(authorized: { true }, didCommit: {
            precondition(inbox.snapshot.cursor == [1] && disk.bytes != nil)
            published += 1
        }) { _ in page }
        precondition(published == 1 && inbox.status == .caughtUp)
        precondition(disk.bytes.flatMap { String(data: $0, encoding: .utf8) }?.contains(id) == false)

        let actionable = try JSONDecoder().decode(ForegroundCallEvent.self, from: Data(
            """
            {"id":"\(id)","expiresAt":130,"kind":"voice","caller":"peer","canDecline":true}
            """.utf8))
        notices = .init()
        notices.apply([actionable], wall: wall, at: start)
        precondition(notices.active?.canDecline == true)
        notices = .init()
        var passiveVideo = video
        passiveVideo.canDecline = true
        notices.apply([passiveVideo], wall: wall, at: start)
        precondition(notices.active?.canDecline == false)

        let callDisk = CallNoticeDisk()
        callDisk.failWrites = true
        let journal = CallDeclineJournal(account: "isolated", disk: callDisk)
        do {
            _ = try journal.reserve(id, now: 100)
            preconditionFailure("must not submit after a write failure")
        } catch { precondition(callDisk.bytes == nil) }
        callDisk.failWrites = false
        let reserved = try journal.reserve(id, now: 100)
        precondition(reserved)
        let reopened = CallDeclineJournal(account: "isolated", disk: callDisk)
        let duplicate = try reopened.reserve(id, now: 130)
        precondition(!duplicate, "restart must not resend")
        let other = CallDeclineJournal(account: "another", disk: callDisk)
        do {
            _ = try other.reserve(videoID, now: 131)
            preconditionFailure("must not reuse another account's journal")
        } catch { }
        let receipt = try JSONDecoder().decode(CallDeclineReceipt.self, from: Data(
            """
            {"account":"isolated","id":"\(id)","caller":"peer","outcome":"unconfirmed"}
            """.utf8))
        precondition(receipt.outcome == .unconfirmed && receipt.id == id && receipt.account == "isolated")
        let dialID = VoiceDialSelection.operationID()
        precondition(dialID.utf8.count == 64 && dialID != VoiceDialSelection.operationID())
        let dialReserved = try reopened.reserve(dialID, now: 132)
        let dialReplay = try reopened.reserve(dialID, now: 133)
        precondition(dialReserved && !dialReplay)
        let ringing = try JSONDecoder().decode(VoiceCallReceipt.self, from: Data(
            """
            {"id":"\(dialID)","phase":"ringing"}
            """.utf8))
        precondition(ringing.id == dialID && ringing.phase == .ringing && !ringing.phase.terminal)
        precondition(VoiceCallReceipt.Phase.peerDeclined.terminal && VoiceCallReceipt.Phase.noAnswer.terminal)
        await checkRingtone()
        print("Call notice checks passed: commit and decline fences, opt-in ringing, cancellation, coalescing, and replay suppression.")
    }

    private static func checkRingtone() async {
        let start = ContinuousClock.now, wall = Date(timeIntervalSince1970: 100.5)
        let account = "fixture_owner", peer = "direct_peer", room = "fixture@chatroom"
        let voice = ForegroundCallEvent(id: String(repeating: "a", count: 64), expiresAt: 130, kind: .voice, caller: peer)
        let group = ForegroundCallEvent(id: String(repeating: "a", count: 64), expiresAt: 129, kind: .conference,
                                        caller: peer, groupId: room)
        let cancel = ForegroundCallEvent(id: voice.id, expiresAt: 130, kind: .cancelled, caller: nil)
        let groupCancel = ForegroundCallEvent(id: group.id, expiresAt: 129, kind: .conferenceCancelled, caller: nil)
        var notices = ForegroundCallNotices()
        let onlyDirect = notices.apply([group, voice], wall: wall, at: start)!
        precondition(onlyDirect.key.kind == .direct && onlyDirect.thread == peer)
        precondition(notices.apply([group, voice], wall: wall, at: start) == nil)
        precondition(notices.apply([cancel], wall: wall, at: start) == nil, "old queued groups don't ring on promotion")
        var otherNotices = ForegroundCallNotices()
        let onlyGroup = otherNotices.apply([voice, cancel, group], wall: wall, at: start)!
        precondition(onlyGroup.key.kind == .group && onlyGroup.thread == room && onlyGroup.key != onlyDirect.key)
        otherNotices = .init()
        precondition(otherNotices.apply([group, groupCancel], wall: wall, at: start) == nil)

        var pacer = ForegroundCallSoundPacer()
        precondition(!pacer.take(onlyDirect, at: onlyDirect.deadline - .seconds(2)))
        precondition(pacer.take(onlyDirect, at: start))
        precondition(!pacer.take(onlyDirect, at: start + .seconds(5)))
        precondition(!pacer.take(onlyGroup, at: start + .seconds(1)))
        precondition(!pacer.take(onlyGroup, at: start + .seconds(4)),
                     "a group dropped during the three-second interval is not played on replay")
        var separated = ForegroundCallSoundPacer()
        precondition(separated.take(onlyDirect, at: start) && separated.take(onlyGroup, at: start + .seconds(3)))

        let disk = CallNoticeDisk()
        let inbox = DemoStore(liveAccount: account, disk: disk)
        let incoming = ChatMessage(id: "8", threadID: room, body: "synthetic", outgoing: false, timestamp: 100)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [incoming], deferred: [])
        }
        precondition(!inbox.foregroundCallSoundEnabled && !inbox.permitsForegroundCallSound(onlyDirect))
        disk.failWrites = true
        precondition(!inbox.setForegroundCallSound(true) && !inbox.foregroundCallSoundEnabled)
        disk.failWrites = false
        precondition(inbox.setForegroundCallSound(true) && !inbox.foregroundChatAlertsEnabled)
        precondition(inbox.permitsForegroundCallSound(onlyDirect) && inbox.permitsForegroundCallSound(onlyGroup))
        let quiet = ThreadPreferences(thread: room, version: String(repeating: "a", count: 64), pinned: false,
                                      muted: true, groupFolded: false, canPin: true, canMute: true)
        precondition(inbox.rememberThreadPreferences(quiet, requested: room))
        precondition(!inbox.permitsForegroundCallSound(onlyGroup))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(reopened.foregroundCallSoundEnabled && !reopened.permitsForegroundCallSound(onlyGroup))
        precondition(reopened.setForegroundCallSound(false) && !reopened.permitsForegroundCallSound(onlyDirect))
    }
}
