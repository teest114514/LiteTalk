import Foundation

private final class MCPFixtureDisk: InboxPersistence {
    var data: Data?
    var reject = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if reject { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@MainActor
private final class SlowMCPFixture: LocalMCPResponder {
    let requests: LocalMCPRequests? = nil
    private(set) var began = false
    private(set) var cancelled = false
    private(set) var stopped = false

    func respond(to body: Data) -> (status: Int, body: Data) {
        preconditionFailure("Listener used the synchronous responder")
    }

    func respondAsynchronously(to body: Data) async -> (status: Int, body: Data) {
        began = true
        do { try await Task.sleep(for: .seconds(10)) } catch { cancelled = Task.isCancelled }
        return (200, Data("fixture".utf8))
    }

    func stop() { stopped = true }
}

@main
@MainActor
private enum LocalMCPChecks {
    static func main() async throws {
        let account = "mcp_fixture"
        let permittedThread = "approved@chatroom"
        let otherThread = "other@chatroom"
        let disk = MCPFixtureDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let now: TimeInterval = 1_800_000_000
        let visible = ChatMessage(id: "123", threadID: permittedThread, body: "approved fixture", outgoing: false,
                                  timestamp: now, mentionIDs: [account])
        let hidden = ChatMessage(id: "124", threadID: otherThread, body: "outside fixture", outgoing: false,
                                 timestamp: now + 1, mentionIDs: [account])
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [visible, hidden], deferred: [])
        }
        let snapshot = disk.data
        var authorized = true
        guard let service = LocalMCPService(store: store, threads: [permittedThread], summaries: nil,
                                            permitted: { authorized }) else { preconditionFailure("Missing test grant") }
        let server = LocalMCPListener()
        try server.start(mode: .loopback, service: service, permitted: { authorized })
        defer { server.stop() }
        let deadline = ContinuousClock.now + .seconds(4)
        while server.status == .starting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let endpoint = server.endpoint, let token = server.token, let url = URL(string: endpoint),
              let port = url.port else { preconditionFailure("No loopback listener") }
        precondition(url.host == "127.0.0.1" && url.path == "/mcp" && token.utf8.count == 64)
        let host = "127.0.0.1:\(port)"

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        func request(_ body: [String: Any], authorization: String? = token,
                     origin: String? = nil) async throws -> (status: Int, payload: Data) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let authorization { request.setValue("Bearer " + authorization, forHTTPHeaderField: "Authorization") }
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            let (bytes, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, bytes)
        }
        func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
            ["jsonrpc": "2.0", "id": 3, "method": method, "params": params]
        }
        func tool(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
            let response = try await request(rpc("tools/call", ["name": name, "arguments": args]))
            precondition(response.status == 200)
            return try dictionary(response.payload)["result"] as! [String: Any]
        }

        let initialization = try await request(rpc("initialize", ["protocolVersion": LocalMCPHTTP.protocolVersion]))
        precondition(initialization.status == 200)
        let initObject = try dictionary(initialization.payload)
        precondition((initObject["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
        let absent = try await request(rpc("tools/list"), authorization: nil)
        let wrong = try await request(rpc("tools/list"), authorization: String(repeating: "a", count: 64))
        let browser = try await request(rpc("tools/list"), origin: "null")
        precondition(absent.status == 401 && wrong.status == 401 && browser.status == 403)
        let tools = try await request(rpc("tools/list"))
        let toolList = String(decoding: tools.payload, as: UTF8.self)
        precondition(toolList.contains("wechat_messages") && !toolList.contains("wechat_send_text"))
        let notification = try await request(["jsonrpc": "2.0", "method": "notifications/initialized"])
        precondition(notification.status == 202 && notification.payload.isEmpty)

        let threadList = try await tool("wechat_threads", ["accountId": "iphone"])
        let threads = try content(threadList)["items"] as! [[String: Any]]
        precondition(threads.count == 1)
        let threadID = threads[0]["id"] as! String
        precondition(threadID != permittedThread && UUID(uuidString: threadID) != nil)
        let history = try await tool("wechat_messages", ["accountId": "iphone", "threadId": threadID])
        let historyText = (history["content"] as! [[String: Any]])[0]["text"] as! String
        precondition(historyText.contains("approved fixture") && !historyText.contains("outside fixture"))
        let wrongThread = try await tool("wechat_messages", ["accountId": "iphone", "threadId": otherThread])
        let wrongAccount = try await tool("wechat_threads", ["accountId": account])
        let write = try await tool("wechat_send_text", ["accountId": "iphone"])
        precondition([wrongThread, wrongAccount, write].allSatisfy { $0["isError"] as? Bool == true })
        let mentioned = try await tool("wechat_mentions", ["accountId": "iphone", "limit": 1])
        let mentions = try content(mentioned)
        precondition(mentions["total"] as? Int == 1 && (mentions["items"] as? [[String: Any]])?.first?["preview"] as? String == "approved fixture")
        precondition(disk.data == snapshot)

        switch LocalMCPHTTP.read(Data("POST /mcp HTTP/1.1\r\nHost: \(host)\r\nHost: other\r\n\r\n".utf8),
                                 authority: host, token: token) {
        case .reject(400): break
        default: preconditionFailure("Duplicated Host must fail")
        }
        switch LocalMCPHTTP.read(Data("GET /mcp HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8),
                                 authority: host, token: token) {
        case .reject(405): break
        default: preconditionFailure("No SSE on GET")
        }
        precondition(LocalMCPHTTP.privateIPv4("192.168.2.12") && !LocalMCPHTTP.privateIPv4("0.0.0.0"))
        precondition(!LocalMCPHTTP.privateIPv4("172.32.1.8") && !LocalMCPHTTP.privateIPv4("192.168.002.1"))

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [visible.key])
        }
        let recalled = try await tool("wechat_search_messages", ["accountId": "iphone", "query": "fixture"])
        let searchItems = try content(recalled)["items"] as! [[String: Any]]
        precondition(searchItems.isEmpty)
        authorized = false
        precondition(service.respond(to: Data()).status == 403)
        server.stop()
        precondition(server.status == .stopped && server.endpoint == nil && server.token == nil)
        try await checkStopCancelsRead()
        if CommandLine.arguments.contains("--listener-only") {
            print("MCP listener checks passed: authenticated loopback, background history, exact scope and in-flight cancellation.")
            return
        }
        try await checkReviewedRequests()
        print("Local MCP checks passed: authenticated loopback, scoped reads, one-use approval, durable deduplication, summary preview, and revocation.")
    }

    private static func checkStopCancelsRead() async throws {
        let service = SlowMCPFixture()
        let listener = LocalMCPListener()
        try listener.start(mode: .loopback, service: service, permitted: { true })
        defer { listener.stop() }
        let ready = ContinuousClock.now + .seconds(2)
        while listener.status == .starting && ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(10)) }
        guard let url = listener.endpoint.flatMap(URL.init(string:)), let token = listener.token else {
            preconditionFailure("No loopback listener for cancellation fixture")
        }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"jsonrpc":"2.0","method":"ping","id":1}"#.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let client = Task { try? await session.data(for: request) }
        let entered = ContinuousClock.now + .seconds(2)
        while !service.began && ContinuousClock.now < entered { try await Task.sleep(for: .milliseconds(10)) }
        precondition(service.began)
        listener.stop()
        let deadline = ContinuousClock.now + .seconds(2)
        while !service.cancelled && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(service.stopped && service.cancelled && listener.status == .stopped)
        let output = await client.value
        precondition(output == nil, "a stopped listener returned its pending payload")
    }

    private static func checkReviewedRequests() async throws {
        let account = "mcp_review"
        let recipient = "granted_peer"
        let outside = "not_granted"
        let disk = MCPFixtureDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let time = Date.now.timeIntervalSince1970 - 10
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "21", threadID: recipient, body: "approved fixture", outgoing: false, timestamp: time),
                .init(id: "22", threadID: outside, body: "outside fixture", outgoing: false, timestamp: time)
            ], deferred: [])
        }
        let board = try LocalScheduledSummary(account: account, disk: MCPFixtureDisk())
        var rule = LocalSummaryRule(id: UUID(), revision: UUID(), title: "Scoped preview",
            sources: [recipient], focus: "", enabled: true, frequency: .daily, timeZoneID: "Asia/Singapore",
            hour: 9, minute: 0, weekday: 2, intervalHours: 1, window: .hours, windowHours: 1,
            customStart: nil, customEnd: nil, nextAt: .now.addingTimeInterval(3600))
        rule.autoRecipients = [outside]
        precondition(board.save(rule, store: store))
        var authorized = true
        let queue = LocalMCPRequests(permitted: { authorized })
        let service = LocalMCPService(store: store, threads: [recipient], summaries: board,
                                      requests: queue, permitted: { authorized })!
        func call(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
            var args = args
            args["accountId"] = "iphone"
            let query = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 4, "method": "tools/call",
                                                                    "params": ["name": name, "arguments": args]])
            let response = service.respond(to: query)
            return try dictionary(response.body)["result"] as! [String: Any]
        }
        let threads = try content(call("wechat_threads", [:]))["items"] as! [[String: Any]]
        let token = threads.first!["id"] as! String
        let initial = disk.data
        let args = ["threadId": token, "text": "Exact draft", "idempotencyKey": "op-1"]
        let first = try content(call("wechat_send_text", args))
        let duplicate = try content(call("wechat_send_text", args))
        precondition(first["status"] as? String == "awaiting_confirmation" && first["submitted"] as? Bool == false)
        precondition(first["requestId"] as? String == duplicate["requestId"] as? String && disk.data == initial)
        let conflict = try call("wechat_send_text", args.merging(["text": "modified"]) { _, new in new })
        let forbidden = try call("wechat_send_text", args.merging(["threadId": outside]) { _, new in new })
        precondition(conflict["isError"] as? Bool == true && forbidden["isError"] as? Bool == true)
        let id = UUID(uuidString: first["requestId"] as! String)!
        guard let approved = queue.begin(id), case .text(let to, let body, let operation) = approved.payload else {
            preconditionFailure("Text approval was not claimed")
        }
        precondition(queue.begin(id) == nil && to == recipient && body == "Exact draft")
        let allowed = { queue.owns(id) }
        var sends = 0
        let driver = KeywordForwardDriver(account: account) { intent in
            sends += 1
            precondition(store.ownsMCPText(intent, operation: operation, to: to, body: body))
            let saved = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.data!)
            precondition(saved.messages.contains { $0.delivery?.mcpApproved == true && $0.delivery?.phase == .submitting })
            return .needsReview
        }
        disk.reject = true
        let failed = await store.submitMCPText(operation: operation, to: to, body: body, permitted: allowed, using: driver)
        precondition(failed == nil && sends == 0)
        disk.reject = false
        let firstResult = await store.submitMCPText(operation: operation, to: to, body: body, permitted: allowed, using: driver)
        queue.finish(id, as: .uncertain)
        precondition(firstResult == .needsReview && sends == 1 && !queue.owns(id))
        let reopened = DemoStore(liveAccount: account, disk: disk)
        let duplicateResult = await reopened.submitMCPText(operation: operation, to: to, body: body, permitted: { true }, using: driver)
        let changedResult = await reopened.submitMCPText(operation: operation, to: to, body: "different", permitted: { true }, using: driver)
        precondition(duplicateResult == .needsReview && changedResult == nil && sends == 1)
        let status = try content(call("xiaomei_request_status", ["requestId": id.uuidString]))
        precondition(status["status"] as? String == "result_uncertain")

        let forbiddenSummary = try call("wechat_scheduled_summary_run", ["ruleId": rule.id.uuidString, "sendNow": true])
        precondition(forbiddenSummary["isError"] as? Bool == true && board.jobs.isEmpty)
        let preview = try content(call("wechat_scheduled_summary_run", ["ruleId": rule.id.uuidString]))
        precondition(preview["status"] as? String == "awaiting_confirmation" && board.jobs.isEmpty)
        let previewID = UUID(uuidString: preview["requestId"] as! String)!
        guard queue.begin(previewID) != nil else { preconditionFailure("No preview approval") }
        let job = await board.previewJob(rule, store: store, permitted: { queue.owns(previewID) }, generate: { input in
            precondition(input.contains("approved fixture") && !input.contains("outside fixture"))
            return "Preview only."
        })
        precondition(job?.phase == .ready && job?.deliveryPlan == nil && job?.scheduled == false)
        queue.finish(previewID, as: .ready, job: job?.id)
        let previewStatus = try content(call("xiaomei_request_status", ["requestId": previewID.uuidString]))
        precondition(previewStatus["status"] as? String == "summary_ready" && sends == 1)
        let pending = try queue.stage(.text(recipient: to, body: body, operation: operation), key: "expiring")
        queue.expire(now: pending.deadline)
        precondition(queue.begin(pending.id) == nil)
        authorized = false
        service.stop()
        precondition(queue.status(id) == nil && queue.current == nil)
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    private static func content(_ result: [String: Any]) throws -> [String: Any] {
        let text = (result["content"] as! [[String: Any]])[0]["text"] as! String
        return try dictionary(Data(text.utf8))
    }
}
