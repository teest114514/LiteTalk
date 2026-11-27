import Foundation

private final class MCPContextDisk: InboxPersistence {
    var bytes: Data?
    var rejectWrites = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !rejectWrites else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@main
@MainActor
private enum LocalMCPContextTextChecks {
    static func main() async throws {
        let disk = MCPContextDisk()
        let account = "fixture_self", room = "fixture@chatroom", other = "other@chatroom", peer = "fixture_direct"
        let member = GroupMember(id: "fixture_member", displayName: "Room Name")
        let owner = GroupMember(id: account, displayName: "Fixture Owner", role: .owner)
        let regular = GroupMember(id: account, displayName: "Fixture Owner")
        let store = DemoStore(liveAccount: account, disk: disk)
        let original = ChatMessage(id: "11", threadID: room, body: "Original fixture", outgoing: false,
                                   timestamp: 1_700_000_000, groupSenderID: member.id)
        let another = ChatMessage(id: "12", threadID: other, body: "Other group fixture", outgoing: false,
                                  timestamp: 1_700_000_001, groupSenderID: member.id)
        let direct = ChatMessage(id: "13", threadID: peer, body: "Direct fixture", outgoing: false, timestamp: 1_700_000_001)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original, another, direct], deferred: [])
        }
        for group in [room, other] {
            precondition(store.rememberRoster(.init(room: group, version: 1, complete: true, members: [owner, member]), requested: group))
        }
        let scope: Set<String> = [room, other, peer]
        let queue = LocalMCPRequests(permitted: { true })
        let grant = LocalMCPService(store: store, threads: scope, summaries: nil, requests: queue,
                                    includeGroupRosters: true, permitted: { true })!
        let restrictedQueue = LocalMCPRequests(permitted: { true })
        let restricted = LocalMCPService(store: store, threads: scope, summaries: nil, requests: restrictedQueue,
                                         permitted: { true })!
        let tokens = Dictionary(uniqueKeysWithValues: items(call(grant, "wechat_threads")!).map {
            ($0["title"] as! String, $0["id"] as! String)
        })
        let roomID = tokens[room]!, otherID = tokens[other]!, directID = tokens[peer]!
        let quote = messageID(grant, roomID)
        let anotherQuote = messageID(grant, otherID)
        let groupMembers = items(call(grant, "wechat_group_info", ["groupId": roomID])!["members"] as! [String: Any])
        let memberID = groupMembers.first { $0["displayName"] as? String == member.displayName }!["id"] as! String
        let selfID = groupMembers.first { $0["isSelf"] as? Bool == true }!["id"] as! String
        let foreignID = items(call(grant, "wechat_group_info", ["groupId": otherID, "search": member.displayName])!["members"] as! [String: Any])[0]["id"] as! String
        let restrictedRoom = items(call(restricted, "wechat_threads")!).first { $0["title"] as? String == room }!["id"] as! String
        precondition(call(restricted, "wechat_send_text", ["threadId": restrictedRoom, "text": "fixture",
            "idempotencyKey": "no-grant", "mentionEveryone": true]) == nil)
        precondition(restrictedQueue.current == nil)

        let base: [String: Any] = ["threadId": roomID, "text": "Fixture reply", "idempotencyKey": "review-text-v1"]
        func request(_ overrides: [String: Any]) -> [String: Any]? {
            call(grant, "wechat_send_text", base.merging(overrides) { _, new in new })
        }
        for bad: [String: Any] in [
            ["replyTo": anotherQuote], ["replyTo": original.id], ["mentionMemberIds": [member.id]],
            ["mentionMemberIds": [foreignID]], ["mentionMemberIds": [selfID]], ["mentionMemberIds": [memberID, memberID]],
            ["threadId": directID, "mentionEveryone": true], ["mentionEveryone": 1],
            ["mentionMemberIds": [memberID], "mentionEveryone": true],
            ["mentionMemberIds": [memberID], "text": String(repeating: "x", count: 4096)]
        ] {
            precondition(request(bad) == nil && queue.current == nil)
        }

        let before = disk.bytes
        let approvedFields: [String: Any] = ["replyTo": quote, "mentionMemberIds": [memberID]]
        let proposal = request(approvedFields)!
        let id = UUID(uuidString: proposal["requestId"] as! String)!
        precondition(proposal["status"] as? String == "awaiting_confirmation" && disk.bytes == before)
        precondition(request(approvedFields)?["requestId"] as? String == id.uuidString)
        precondition(request([:]) == nil) // Same durable key cannot become plain text.
        guard let entry = queue.begin(id), case .contextText(let to, let body, let operation, let context) = entry.payload
        else { preconditionFailure("Missing pending reviewed text") }
        precondition(queue.begin(id) == nil && to == room && context.quote?.key == original.key)
        precondition(context.ids == [member.id] && context.render(body) == "@Room Name\u{2005}Fixture reply")
        var sends = 0
        let driver = KeywordForwardDriver(account: account) { intent in
            sends += 1
            precondition(store.ownsMCPText(intent, operation: operation, to: to, body: body, context: context))
            precondition(!store.ownsMCPText(intent, operation: operation, to: to, body: body))
            precondition(intent.body == "@Room Name\u{2005}Fixture reply" && intent.quote?.body == original.body &&
                         intent.mentions == [member.id] && !intent.mentionEveryone)
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(saved.messages.contains { $0.delivery?.phase == .submitting && $0.quoteServerID == "11" &&
                $0.mentionIDs == [member.id] && $0.delivery?.mcpApproved == true })
            return .accepted("456")
        }
        disk.rejectWrites = true
        let blocked = await store.submitMCPText(operation: operation, to: to, body: body, context: context,
                                                permitted: { queue.owns(id) }, using: driver)
        precondition(blocked == nil && sends == 0)
        disk.rejectWrites = false
        let delivered = await store.submitMCPText(operation: operation, to: to, body: body, context: context,
                                                  permitted: { queue.owns(id) }, using: driver)
        queue.finish(id, as: .delivery(delivered))
        precondition(delivered == .accepted && sends == 1)
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let duplicate = await reopened.submitMCPText(operation: operation, to: to, body: body, context: context,
                                                     permitted: { true }, using: driver)
        let wrongContext = await reopened.submitMCPText(operation: operation, to: to, body: body, permitted: { true }, using: driver)
        precondition(duplicate == .accepted && wrongContext == nil && sends == 1)
        let recall = call(grant, "wechat_recall", ["requestId": id.uuidString])
        precondition(recall?["status"] as? String == "awaiting_confirmation")
        queue.decline(UUID(uuidString: recall!["requestId"] as! String)!)

        let fresh = request(["idempotencyKey": "mention-everyone", "mentionEveryone": true])!
        let allID = UUID(uuidString: fresh["requestId"] as! String)!
        guard let all = queue.begin(allID),
              case .contextText(let allTo, let allBody, let allOperation, let allContext) = all.payload
        else { preconditionFailure("Missing reviewed @everyone") }
        precondition(allContext.everyone && allContext.ids.isEmpty && allContext.render(allBody).hasPrefix(MentionScope.everyonePrefix))
        precondition(store.rememberRoster(.init(room: room, version: 2, complete: true, members: [regular, member]), requested: room))
        let noPrivilege = await store.submitMCPText(operation: allOperation, to: allTo, body: allBody, context: allContext,
                                                    permitted: { queue.owns(allID) }, using: driver)
        precondition(noPrivilege == nil && sends == 1)
        queue.finish(allID, as: .delivery(noPrivilege))
        precondition(request(["idempotencyKey": "not-owner", "mentionEveryone": true]) == nil)

        let pending = request(approvedFields.merging(["idempotencyKey": "stale-context"]) { _, value in value })!
        let pendingID = UUID(uuidString: pending["requestId"] as! String)!
        guard let staged = queue.begin(pendingID),
              case .contextText(let staleTo, let staleBody, let staleOperation, let staleContext) = staged.payload
        else { preconditionFailure("Missing second request") }
        let renamed = GroupMember(id: member.id, displayName: "New Room Name")
        precondition(store.rememberRoster(.init(room: room, version: 3, complete: true, members: [regular, renamed]), requested: room))
        precondition(!store.permitsMCPTextContext(staleContext, to: staleTo))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [original.key])
        }
        let stale = await store.submitMCPText(operation: staleOperation, to: staleTo, body: staleBody, context: staleContext,
                                              permitted: { queue.owns(pendingID) }, using: driver)
        precondition(stale == nil && sends == 1)
        queue.finish(pendingID, as: .delivery(stale))
        precondition(request(["replyTo": quote, "idempotencyKey": "recalled"]) == nil)
        print("LocalMCPContextTextChecks: scoped quotes, mention tokens and role, phone review, stale context and durable no-replay passed")
    }

    private static func messageID(_ grant: LocalMCPService, _ thread: String) -> String {
        let row = items(call(grant, "wechat_history", ["threadId": thread])!)[0]
        return (row["record"] as! [String: Any])["id"] as! String
    }

    private static func items(_ reply: [String: Any]) -> [[String: Any]] { reply["items"] as! [[String: Any]] }

    private static func call(_ grant: LocalMCPService, _ name: String, _ arguments: [String: Any] = [:]) -> [String: Any]? {
        var args = arguments
        args["accountId"] = "iphone"
        let rpc = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": name, "arguments": args]])
        let reply = grant.respond(to: rpc)
        guard reply.status == 200, let value = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = value["result"] as? [String: Any], result["isError"] as? Bool != true,
              let content = result["content"] as? [[String: Any]], let text = content.first?["text"] as? String
        else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
}
