import Foundation

private final class MCPGroupDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPGroupChecks {
    static func main() async throws {
        let disk = MCPGroupDisk()
        let account = "fixture_owner"
        let room = "allowed@chatroom"
        let secondary = "second@chatroom"
        let hidden = "ungranted@chatroom"
        let member = "private_wxid_member"
        let store = DemoStore(liveAccount: account, disk: disk)
        let rows = [room, secondary, hidden, member].enumerated().map { index, thread in
            ChatMessage(id: String(100 + index), threadID: thread, body: "fixture", outgoing: false, timestamp: 1_700_000_000)
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: rows, deferred: [])
        }
        let own = GroupMember(id: account, displayName: account, role: .owner)
        let alex = GroupMember(id: member, displayName: "Alex in room", nickname: "Aster")
        let other = GroupMember(id: "private_wxid_other", displayName: "Bee")
        for (name, roomID) in [("Allowed", room), ("Second", secondary), ("Hidden", hidden)] {
            precondition(store.rememberContact(.init(id: roomID, displayName: name), requested: roomID))
            precondition(store.rememberRoster(.init(room: roomID, version: 1, complete: roomID != secondary,
                                                   members: [own, alex, other]), requested: roomID))
        }
        precondition(store.rememberContact(.init(id: member, displayName: "PrivateRemark", alias: "PrivateAlias"),
                                          requested: member))
        let unchanged = disk.bytes
        let allowed: Set<String> = [room, secondary]
        let basic = LocalMCPService(store: store, threads: allowed, summaries: nil, permitted: { true })!
        precondition(!String(decoding: rpc(basic, "tools/list").body, as: UTF8.self).contains("wechat_group_info"))
        let basicRoom = groupTokens(basic)["Allowed"]!
        precondition(call(basic, "wechat_group_info", ["groupId": basicRoom])["isError"] as? Bool == true)

        var consent = true
        let service = LocalMCPService(store: store, threads: allowed, summaries: nil,
                                      includeGroupRosters: true, permitted: { consent })!
        precondition(String(decoding: rpc(service, "tools/list").body, as: UTF8.self).contains("wechat_group_info"))
        let threads = groupTokens(service)
        precondition(threads.count == 2 && threads["Hidden"] == nil)
        let firstRoom = threads["Allowed"]!
        let otherRoom = threads["Second"]!
        let first = content(call(service, "wechat_group_info", ["groupId": firstRoom, "limit": 1]))
        precondition(first["cachedMemberCount"] as? Int == 3 && first["rosterState"] as? String == "cached_complete")
        precondition(first["membershipAbsence"] as? String == "unconfirmed")
        let page = first["members"] as! [String: Any]
        let alexRow = (page["items"] as! [[String: Any]])[0]
        let alexToken = alexRow["id"] as! String
        let cursor = page["nextCursor"] as! String
        precondition(alexRow["displayName"] as? String == "Alex in room" && alexToken != member)
        let exact = content(call(service, "wechat_group_info", ["groupId": firstRoom, "memberId": alexToken]))
        precondition(items(exact).count == 1 && items(exact).first?["nickname"] as? String == "Aster")
        let next = content(call(service, "wechat_group_info", ["groupId": firstRoom, "cursor": cursor, "limit": 2]))
        precondition(items(next).count == 2 && items(next).allSatisfy { $0["displayName"] as? String != account })
        for bad: [String: Any] in [
            ["groupId": hidden], ["groupId": basicRoom], ["groupId": otherRoom, "cursor": cursor],
            ["groupId": firstRoom, "cursor": cursor, "search": "Aster"], ["groupId": firstRoom, "memberId": member],
            ["groupId": otherRoom, "memberId": alexToken], ["groupId": firstRoom, "memberId": alexToken, "limit": 1],
        ] {
            precondition(call(service, "wechat_group_info", bad)["isError"] as? Bool == true)
        }
        let partial = content(call(service, "wechat_group_info", ["groupId": otherRoom]))
        precondition(partial["rosterState"] as? String == "cached_partial")
        for query in ["PrivateRemark", "PrivateAlias", member, account] {
            let result = content(call(service, "wechat_group_info", ["groupId": firstRoom, "search": query]))
            precondition(items(result).isEmpty)
        }
        let byName = content(call(service, "wechat_group_info", ["groupId": firstRoom, "search": "Alex Aster"]))
        precondition(items(byName).first?["id"] as? String == alexToken)
        precondition(disk.bytes == unchanged, "tools must not change the account or sync")

        precondition(store.rememberRoster(.init(room: room, version: 2, complete: true, members: [own, other]), requested: room))
        precondition(call(service, "wechat_group_info", ["groupId": firstRoom, "memberId": alexToken])["isError"] as? Bool == true)
        precondition(store.rememberRoster(.init(room: room, version: 3, complete: true, members: [other]), requested: room))
        let unavailable = content(call(service, "wechat_group_info", ["groupId": firstRoom]))
        precondition(unavailable["rosterState"] as? String == "unavailable" && items(unavailable).isEmpty)
        consent = false
        precondition(rpc(service, "tools/list").status == 403)
        print("MCP group checks passed: opt-in, scoped pagination, private field exclusion, membership changes and revocation.")
    }

    private static func rpc(_ service: LocalMCPService, _ method: String,
                            _ params: [String: Any] = [:]) -> (status: Int, body: Data) {
        service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "method": method, "params": params, "id": 1, "jsonrpc": "2.0",
        ]))
    }

    private static func call(_ service: LocalMCPService, _ tool: String, _ args: [String: Any]) -> [String: Any] {
        var input = args
        input["accountId"] = "iphone"
        let reply = rpc(service, "tools/call", ["name": tool, "arguments": input])
        precondition(reply.status == 200)
        let object = try! JSONSerialization.jsonObject(with: reply.body) as! [String: Any]
        return object["result"] as! [String: Any]
    }

    private static func content(_ reply: [String: Any]) -> [String: Any] {
        let text = (reply["content"] as! [[String: Any]])[0]["text"] as! String
        return try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    private static func groupTokens(_ service: LocalMCPService) -> [String: String] {
        let rows = content(call(service, "wechat_threads", [:]))["items"] as! [[String: Any]]
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["title"] as! String, $0["id"] as! String) })
    }

    private static func items(_ group: [String: Any]) -> [[String: Any]] {
        (group["members"] as! [String: Any])["items"] as! [[String: Any]]
    }
}
