import Foundation

private final class MCPVoiceDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPVoiceChecks {
    static func main() async {
        let account = "fixture_self", peer = "fixture_peer", member = "member1"
        let group = "fixture@chatroom", otherGroup = "other@chatroom", hidden = "ungranted"
        let disk = MCPVoiceDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [peer, group, otherGroup, hidden].enumerated().map {
                .init(id: String(10 + $0.offset), threadID: $0.element, body: "fixture", outgoing: false, timestamp: 4)
            }, deferred: [])
        }
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: [peer, group, otherGroup, hidden])
        }
        let roster = [GroupMember(id: account, displayName: "Owner"), GroupMember(id: member, displayName: "Member")]
        for room in [group, otherGroup] {
            precondition(store.rememberRoster(.init(room: room, version: 1, complete: true, members: roster), requested: room))
        }
        let original = disk.bytes
        var allowed = true
        var states: [String: LocalMCPVoiceState] = [:]
        let queue = LocalMCPRequests(permitted: { allowed })
        let grants: Set<String> = [peer, group, otherGroup]
        let service = LocalMCPService(store: store, threads: grants, summaries: nil, requests: queue, includeGroupRosters: true,
                                      voiceState: { states[$0] ?? .init() }, permitted: { allowed })!
        let off = LocalMCPService(store: store, threads: grants, summaries: nil, requests: queue, permitted: { true })!
        let readonly = LocalMCPService(store: store, threads: grants, summaries: nil, voiceState: { _ in .init() }, permitted: { true })!
        let threads = call(service, "wechat_threads", [:])!["items"] as! [[String: Any]]
        let tokens = Dictionary(uniqueKeysWithValues: threads.map { ($0["title"] as! String, $0["id"] as! String) })
        let direct = tokens[peer]!, room = tokens[group]!, other = tokens[otherGroup]!
        func voice(_ action: String, thread: String, key: String? = nil, ids: [String]? = nil,
                   incoming: String? = nil) -> [String: Any]? {
            var args: [String: Any] = ["action": action, "threadId": thread]
            args["idempotencyKey"] = key
            args["memberIds"] = ids
            args["incomingId"] = incoming
            return call(service, "wechat_call", args)
        }
        func poll(_ id: UUID) -> [String: Any]? {
            call(service, "xiaomei_request_status", ["requestId": id.uuidString])
        }
        func request(_ result: [String: Any]?) -> UUID {
            precondition(result?["status"] as? String == "awaiting_confirmation")
            return UUID(uuidString: result!["requestId"] as! String)!
        }
        func expect(_ id: UUID, thread: String, intent: LocalMCPVoiceAction.Intent) -> String {
            guard let entry = queue.status(id), case .call(let action, let operation) = entry.payload
            else { preconditionFailure("voice proposal not frozen") }
            precondition(action == .init(thread: thread, intent: intent))
            return operation
        }
        let statusArgs = ["action": "status", "threadId": direct]
        precondition(call(off, "wechat_call", statusArgs) == nil && call(readonly, "wechat_call", statusArgs) == nil)
        precondition(tokens[hidden] == nil && voice("dial", thread: hidden, key: "one") == nil)
        precondition(voice("status", thread: direct)?["phase"] as? String == "no_active_call")
        precondition(voice("conference_join", thread: room, key: "join") == nil)
        precondition(voice("hangup", thread: room, key: "end") == nil)
        precondition(voice("dial", thread: room, key: "one") == nil && voice("dial", thread: direct) == nil)

        let id = request(voice("dial", thread: direct, key: "one"))
        let operation = expect(id, thread: peer, intent: .dial)
        precondition(!queue.permitsApprovedCall(id) && disk.bytes == original)
        precondition(voice("dial", thread: direct, key: "one")?["requestId"] as? String == id.uuidString)
        precondition(queue.begin(id) != nil && queue.permitsApprovedCall(id))
        queue.finish(id, as: .callHandedOff)
        precondition(poll(id)?["submitted"] as? Bool == false && poll(id)?["status"] as? String == "phone_approved")
        precondition(queue.permitsApprovedCall(id) && !queue.permitsApprovedCall(id, now: .now + .seconds(121)))
        precondition(store.reserveReviewedCall(operation, thread: peer))
        precondition(!store.reserveReviewedCall(operation, thread: peer))
        precondition(voice("dial", thread: direct, key: "one")?["status"] as? String == "approval_consumed")
        let reopened = DemoStore(liveAccount: account, disk: disk)
        precondition(!reopened.reserveReviewedCall(operation, thread: peer))

        let phone = ForegroundCallNotices.Notice(id: String(repeating: "a", count: 64), caller: peer,
            video: false, canDecline: true, canAnswer: true, deadline: .now + .seconds(24))
        let beforeIncoming = disk.bytes
        states[peer] = .init(incoming: phone)
        let incoming = voice("status", thread: direct)!["incoming"] as! [String: Any]
        let token = incoming["incomingId"] as! String
        precondition(Set(incoming.keys) == ["incomingId", "canAnswer", "canDecline"] &&
                     token != phone.id && disk.bytes == beforeIncoming)
        precondition(voice("answer", thread: direct, key: "answer") == nil &&
                     voice("answer", thread: direct, key: "answer", incoming: phone.id) == nil &&
                     voice("decline", thread: room, key: "decline", incoming: token) == nil)
        let answer = request(voice("answer", thread: direct, key: "answer", incoming: token))
        _ = expect(answer, thread: peer, intent: .answer(phone))
        let frozen = LocalMCPVoiceAction(thread: peer, intent: .answer(phone))
        precondition(frozen.permitsIncoming(phone) && frozen.needsMicrophone &&
                     !frozen.permitsIncoming(phone, at: phone.deadline) && !frozen.permitsIncoming(nil))
        precondition(!queue.permitsApprovedCall(answer) && queue.status(answer)?.validUntil == phone.deadline &&
                     disk.bytes == beforeIncoming)
        precondition(queue.begin(answer, now: phone.deadline) == nil && queue.status(answer)?.phase == .expired)

        let next = ForegroundCallNotices.Notice(id: String(repeating: "b", count: 64), caller: peer,
            video: false, canDecline: true, canAnswer: false, deadline: .now + .seconds(28))
        states[peer] = .init(incoming: next)
        precondition(!frozen.permitsIncoming(next) && voice("decline", thread: direct, key: "decline", incoming: token) == nil)
        let nextToken = (voice("status", thread: direct)!["incoming"] as! [String: Any])["incomingId"] as! String
        precondition(nextToken != token && voice("answer", thread: direct, key: "next", incoming: nextToken) == nil)
        let decline = request(voice("decline", thread: direct, key: "decline", incoming: nextToken))
        let declineOperation = expect(decline, thread: peer, intent: .decline(next))
        let reject = LocalMCPVoiceAction(thread: peer, intent: .decline(next))
        precondition(!reject.needsMicrophone && reject.permitsIncoming(next) && !reject.permitsIncoming(phone))
        precondition(queue.begin(decline) != nil && queue.permitsApprovedCall(decline))
        precondition(store.reserveReviewedCall(declineOperation, thread: peer))
        queue.finish(decline, as: .voiceHandoff(.declined(.declined)))
        precondition(poll(decline)?["status"] as? String == "call_declined" && poll(decline)?["submitted"] as? Bool == true)
        precondition(voice("decline", thread: direct, key: "decline", incoming: nextToken)?["status"] as? String == "approval_consumed")
        precondition(LocalMCPRequests.Phase.voiceHandoff(.declined(.ended)) == .callInvitationEnded &&
                     LocalMCPRequests.Phase.voiceHandoff(.declined(.unconfirmed)) == .uncertain)
        var video = ForegroundCallNotices.Notice(id: String(repeating: "c", count: 64), caller: peer,
            video: true, canDecline: false, canAnswer: true, deadline: .now + .seconds(20))
        states[peer] = .init(incoming: video)
        precondition(voice("status", thread: direct)?["incoming"] == nil)
        video = .init(id: video.id, caller: hidden, video: false, canDecline: true, canAnswer: true, deadline: video.deadline)
        states[peer] = .init(incoming: video)
        precondition(voice("status", thread: direct)?["incoming"] == nil)
        states[peer] = nil

        let groupInfo = call(service, "wechat_group_info", ["groupId": room])!
        let rows = (groupInfo["members"] as! [String: Any])["items"] as! [[String: Any]]
        let opaque = rows.first { $0["displayName"] as? String == "Member" }!["id"] as! String
        let own = rows.first { $0["isSelf"] as? Bool == true }!["id"] as! String
        for (target, ids) in [(other, [opaque]), (room, [member]), (room, [opaque, opaque]), (room, [own])] {
            precondition(voice("conference_start", thread: target, key: "group", ids: ids) == nil)
        }
        let start = request(voice("conference_start", thread: room, key: "group", ids: [opaque]))
        _ = expect(start, thread: group, intent: .start([member]))
        queue.decline(start)
        precondition(!queue.permitsApprovedCall(start))
        states[group] = .init(invitation: "fixture_invite")
        precondition(voice("conference_start", thread: room, key: "group-next", ids: [opaque]) == nil)
        let join = request(voice("conference_join", thread: room, key: "join"))
        _ = expect(join, thread: group, intent: .join(invitation: "fixture_invite"))
        queue.decline(join)
        states[group] = .init(call: "fixture_call", phase: .ready, canInvite: false)
        precondition(voice("invite", thread: room, key: "invite", ids: [opaque]) == nil)
        states[group]?.canInvite = true
        let invite = request(voice("invite", thread: room, key: "invite", ids: [opaque]))
        _ = expect(invite, thread: group, intent: .invite(call: "fixture_call", members: [member]))
        queue.decline(invite)
        let hangup = request(voice("hangup", thread: room, key: "end"))
        _ = expect(hangup, thread: group, intent: .hangup(call: "fixture_call"))
        precondition(voice("status", thread: room)?["phase"] as? String == "ready")
        precondition(voice("status", thread: direct)?["phase"] as? String == "no_active_call")
        precondition(queue.begin(hangup) != nil && queue.permitsApprovedCall(hangup))
        allowed = false
        precondition(!queue.permitsApprovedCall(hangup) && poll(hangup) == nil)
        print("MCP voice checks passed: scoped call and incoming handles, expiry, voice-only approval, revocation and durable duplicate prevention.")
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> [String: Any]? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try! JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let block = (result["content"] as? [[String: Any]])?.first, let message = block["text"] as? String
        else { return nil }
        return try! JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
    }
}
