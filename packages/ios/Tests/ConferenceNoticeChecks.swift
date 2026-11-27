import Foundation

@main
private enum ConferenceNoticeChecks {
    static func main() throws {
        let now = ContinuousClock.now
        let wall = Date(timeIntervalSince1970: 100)
        let first = String(repeating: "a", count: 64)
        let second = String(repeating: "b", count: 64)
        let third = String(repeating: "c", count: 64)
        let decode = JSONDecoder()
        let invite = try decode.decode(ForegroundCallEvent.self, from: Data("""
        {"id":"\(first)","expiresAt":125,"kind":"conference","groupId":"room@chatroom","caller":"peer","canJoin":true}
        """.utf8))
        let cancel = try decode.decode(ForegroundCallEvent.self, from: Data("""
        {"id":"\(first)","expiresAt":129,"kind":"conference_cancelled"}
        """.utf8))
        let another = ForegroundCallEvent(id: second, expiresAt: 120, kind: .conference,
                                          caller: "other", groupId: "other@chatroom")
        let bad = ForegroundCallEvent(id: third, expiresAt: 129, kind: .conference,
                                      caller: "peer", groupId: "ordinary-peer")
        var notices = ForegroundCallNotices()
        notices.apply([invite, bad, another], wall: wall, at: now)
        precondition(notices.active == nil)
        precondition(notices.conference?.id == first && notices.conference?.groupID == "room@chatroom")
        precondition(notices.conference?.canJoin == true && notices.conferences.last?.canJoin == false)
        precondition(notices.conferences.map(\.id) == [first, second])
        precondition(notices.nextDeadline == now.advanced(by: .seconds(20)))
        notices.apply([cancel, invite], wall: wall, at: now)
        precondition(notices.conferences.map(\.id) == [second])
        notices.hideConference(id: first)
        precondition(notices.conference?.id == second)
        notices.expire(at: now.advanced(by: .seconds(20)))
        precondition(notices.conference == nil && notices.nextDeadline == nil)

        // A group tombstone is not a direct-call tombstone, even if a synthetic ID is shared.
        let direct = ForegroundCallEvent(id: first, expiresAt: 128, kind: .voice, caller: "peer")
        notices = .init()
        notices.apply([direct, cancel, invite], wall: wall, at: now)
        precondition(notices.conference == nil && notices.active?.id == first)
        notices.apply([another], wall: wall, at: now)
        notices.hideConference(id: second)
        notices.apply([another], wall: wall, at: now)
        precondition(notices.conference == nil && notices.active?.id == first)
        print("Conference notices: decode, queue, expiry, cancellation and replay isolation passed.")
    }
}
