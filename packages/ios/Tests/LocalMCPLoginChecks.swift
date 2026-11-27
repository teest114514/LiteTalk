import Foundation

@main
@MainActor
private enum LocalMCPLoginChecks {
    static func main() async throws {
        let lease = UUID()
        var state = LocalMCPLogin.Snapshot(lease: lease, stage: .idle, canForget: true, canStart: true)
        var image: LocalMCPLogin.QR?
        var foreground = true
        let grant = LocalMCPLogin(permitted: { foreground }, snapshot: { state }, qr: { image })
        let listener = LocalMCPListener()
        try listener.start(mode: .loopback, service: grant, permitted: { foreground })
        defer { listener.stop() }
        let deadline = ContinuousClock.now + .seconds(4)
        while listener.status == .starting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let url = try required(listener.endpoint.flatMap(URL.init(string:)))
        let token = try required(listener.token)
        precondition(url.host == "127.0.0.1" && listener.approvalQueue == nil)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }

        func rpc(_ method: String, _ params: [String: Any] = [:]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        }
        func tool(_ action: String, _ args: [String: Any] = [:], name: String = "wechat_login") throws -> Data {
            var args = args
            args["action"] = action
            return try rpc("tools/call", ["name": name, "arguments": args])
        }
        func post(_ body: Data, using bearer: String?) async throws -> (Int, Data) {
            var request = URLRequest(url: url, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
            let (data, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, data)
        }
        func result(_ bytes: Data) throws -> [String: Any] {
            let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
            return try required(envelope?["result"] as? [String: Any])
        }
        func call(_ action: String, _ args: [String: Any] = [:], name: String = "wechat_login") throws -> Reply {
            let response = grant.respond(to: try tool(action, args, name: name))
            precondition(response.status == 200)
            return try Reply(result(response.body))
        }

        let list = try rpc("tools/list")
        let missing = try await post(list, using: nil)
        let wrong = try await post(list, using: String(repeating: "x", count: 64))
        precondition(missing.0 == 401 && wrong.0 == 401)
        let listed = try await post(list, using: token)
        let tools = try result(listed.1)["tools"] as? [[String: Any]]
        precondition(listed.0 == 200 && tools?.compactMap { $0["name"] as? String } == ["wechat_login"])

        let invalid: [(String, [String: Any])] = [
            ("status", ["accountId": "other"]), ("status", ["threadId": "private"]),
            ("forget", [:]), ("forget", ["confirm": 1]), ("start", ["force": 1]),
            ("wait", ["timeoutMs": true]), ("wait", ["timeoutMs": 300001]),
            ("wait", ["operationId": UUID().uuidString])
        ]
        for (action, args) in invalid {
            let answer = try call(action, args)
            precondition(answer.isError && grant.current == nil)
        }
        let crossTool = try call("status", name: "wechat_history")
        precondition(crossTool.isError)
        let idle = try call("status")
        precondition(idle.state["state"] as? String == "idle" && idle.state["accountId"] as? String == "iphone")

        let start = try await post(tool("start", ["force": true]), using: token)
        let initial = try Reply(result(start.1))
        let id = try required(initial.operation)
        precondition(start.0 == 200 && initial.review == "awaiting_confirmation")
        let duplicate = try call("start", ["force": true])
        let different = try call("start")
        precondition(duplicate.operation == id && different.isError && state.stage == .idle)
        let approved = try required(grant.begin(id))
        precondition(approved.action == .start(force: true) && grant.owns(approved))
        precondition(grant.begin(id) == nil)
        state = .init(lease: lease, stage: .awaitingScan, canDisconnect: true)
        grant.finish(id, as: .started)
        precondition(!grant.owns(approved))

        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00])
        let firstQR = UUID()
        image = .init(challenge: firstQR, png: png)
        let poll = ["operationId": id.uuidString]
        let before = try call("wait", poll)
        let activeStart = try call("start")
        precondition(before.image == nil && before.review == "started" && activeStart.operation == id)
        precondition(!grant.shareQR(UUID()))
        precondition(grant.shareQR(firstQR, now: .now - .seconds(31)))
        let expired = try call("wait", poll)
        precondition(expired.image == nil)
        precondition(grant.shareQR(firstQR))
        let shared = try call("wait", poll)
        let privateStatus = try call("status", poll)
        precondition(shared.image == png && privateStatus.image == nil)
        let secondQR = UUID()
        image = .init(challenge: secondQR, png: png)
        let replacement = try call("wait", poll)
        precondition(replacement.image == nil)
        precondition(grant.shareQR(secondQR))
        state = .init(lease: UUID(), stage: .awaitingScan)
        let stale = try call("wait", poll)
        precondition(stale.image == nil)
        state = .init(lease: lease, stage: .awaitingApproval)
        let scanned = try call("wait", poll)
        precondition(scanned.image == nil && !grant.shareQR(secondQR))

        state = .init(lease: lease, stage: .connected, saved: true, canDisconnect: true, canLogout: true, canForget: true)
        let logout = try call("logout")
        let logoutID = try required(logout.operation)
        precondition(logout.review == "awaiting_confirmation")
        state = .init(lease: UUID(), stage: .connected, canLogout: true)
        precondition(grant.begin(logoutID) == nil)
        let cancelled = try call("wait", ["operationId": logoutID.uuidString])
        precondition(cancelled.review == "not_applied")
        let approvedLogout = try required(call("logout").operation)
        let ownerDecision = try required(grant.begin(approvedLogout))
        precondition(ownerDecision.action == .logout)
        state = .init(lease: UUID(), stage: .idle, saved: true, canForget: true)
        grant.finish(approvedLogout, as: .logoutRejected)
        let receipt = try call("wait", ["operationId": approvedLogout.uuidString])
        precondition(receipt.review == "logout_rejected")
        let forget = try required(call("forget", ["confirm": true]).operation)
        let request = try required(grant.current)
        precondition(request.id == forget)
        grant.expire(now: request.deadline)
        let timeout = try call("wait", ["operationId": forget.uuidString])
        precondition(timeout.review == "expired")
        let next = try required(call("forget", ["confirm": true]).operation)
        grant.decline(next)
        let declined = try call("wait", ["operationId": next.uuidString])
        precondition(declined.review == "declined")

        let status = try tool("status")
        foreground = false
        precondition(grant.respond(to: status).status == 403)
        listener.stop()
        foreground = true
        let stopped = grant.respond(to: status)
        precondition(stopped.status == 403 && stopped.body.isEmpty && listener.token == nil)
        print("LocalMCPLoginChecks: loopback auth, review, receipt isolation, QR scope and revocation passed")
    }

    private enum FixtureIssue: Error { case missingValue }

    nonisolated static func required<T>(_ value: T?) throws -> T {
        guard let value else { throw FixtureIssue.missingValue }
        return value
    }

    private struct Reply {
        let isError: Bool
        let state: [String: Any]
        let image: Data?
        var operation: UUID? { (state["operationId"] as? String).flatMap(UUID.init(uuidString:)) }
        var review: String? { state["requestStatus"] as? String }

        init(_ result: [String: Any]) throws {
            isError = result["isError"] as? Bool == true
            let content = try required(result["content"] as? [[String: Any]])
            let text = try required(content.first?["text"] as? String)
            state = isError ? [:] : try required(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            image = (content.first { $0["type"] as? String == "image" }?["data"] as? String).flatMap { Data(base64Encoded: $0) }
        }
    }
}
