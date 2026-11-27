import Foundation

private final class WebCardFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
private enum LocalMCPWebCardChecks {
    static func main() async {
        let account = "fixture_self", room = "fixture_chat", other = "different_chat"
        let address = "https://example.invalid/quoted?item=fixture"
        let originalAddress = "https://example.invalid/different?item=original"
        let shadowAddress = "https://different.invalid/hidden-path"
        let card = LinkCard(kind: .link, title: "Inline card", summary: "Quoted summary", url: address,
                            source: "Fixture publisher", durationSeconds: nil)
        let originalCard = LinkCard(kind: .video, title: "Local counterpart", summary: nil, url: originalAddress,
                                    source: nil, durationSeconds: nil)
        let shadowCard = LinkCard(kind: .link, title: "Other chat", summary: nil, url: shadowAddress,
                                  source: nil, durationSeconds: nil)
        let original = ChatMessage(id: "7", threadID: room, body: "链接卡片", outgoing: false,
                                   timestamp: 1, attachedLink: originalCard)
        let shadow = ChatMessage(id: "7", threadID: other, body: "链接卡片", outgoing: false,
                                 timestamp: 1, attachedLink: shadowCard)
        let parent = ChatMessage(id: "9", threadID: room, body: "Quote reply", outgoing: false, timestamp: 3,
                                 quoteServerID: "7", embeddedQuote: .init(kind: .link, text: "Inline card", truncated: false))
        let embeddedOnly = ChatMessage(id: "10", threadID: room, body: "Quote without original", outgoing: false, timestamp: 2,
                                   quoteServerID: "8", embeddedQuote: .init(kind: .link, text: "Inline card", truncated: false, link: card))
        let store = DemoStore(liveAccount: account, disk: WebCardFixtureDisk())
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [parent, original, embeddedOnly, shadow], deferred: [])
        }
        precondition(store.quotedWebLink(for: parent.key) == nil)
        precondition(store.quotedWebLink(for: embeddedOnly.key)?.address.absoluteString == address)
        var enriched = parent
        enriched.embeddedQuote?.link = card
        let update = enriched
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [update], deferred: [])
        }
        let current = store.quotedWebLink(for: parent.key)!
        precondition(current.isQuoted && current.card == card && current.address.absoluteString == address)
        precondition(store.isCurrentWebLink(current) && store.webLink(for: parent.key) == nil)
        precondition(store.webLink(for: original.key)?.address.absoluteString == originalAddress)

        let disabled = LocalMCPService(store: store, threads: [room], summaries: nil, permitted: { true })!
        let granted = LocalMCPService(store: store, threads: [room], summaries: nil, includeWebLinks: true, permitted: { true })!
        let (disabledIDs, disabledHistory) = ids(disabled)
        let (grantedIDs, grantedHistory) = ids(granted)
        precondition(!grantedHistory.contains(address) && !grantedHistory.contains(originalAddress) && !disabledHistory.contains(address))
        let grantedParent = grantedIDs[parent.body]!, disabledParent = disabledIDs[parent.body]!
        func readQuote(_ service: LocalMCPService, _ id: String) -> [String: Any]? {
            call(service, "wechat_media", ["messageId": id, "quote": true])?["quote"] as? [String: Any]
        }
        let hidden = readQuote(disabled, disabledParent)!
        precondition(hidden["link"] == nil && hidden["text"] as? String == "Inline card")
        precondition(readQuote(disabled, grantedParent) == nil && readQuote(granted, disabledParent) == nil)
        let quote = readQuote(granted, grantedParent)!
        let view = quote["link"] as! [String: Any]
        precondition(view["url"] as? String == address && view["summary"] as? String == "Quoted summary")
        precondition(view["thumbnailURL"] == nil && view["channelsPacket"] == nil)
        let originalID = quote["originalMessageId"] as! String
        let exact = call(granted, "wechat_message", ["messageId": originalID])!
        precondition((exact["link"] as? [String: Any])?["url"] as? String == originalAddress)
        precondition(call(disabled, "wechat_message", ["messageId": disabledIDs["链接"]!])?["link"] == nil)
        let only = readQuote(granted, grantedIDs[embeddedOnly.body]!)!
        precondition(only["originalMessageId"] == nil && (only["link"] as? [String: Any])?["url"] as? String == address)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [update], deferred: [], recalls: [original.key])
        }
        precondition(!store.isCurrentWebLink(current) && store.quotedWebLink(for: parent.key) == nil)
        let recalled = readQuote(granted, grantedParent)!
        precondition(recalled["state"] as? String == "recalled" && recalled["link"] == nil && recalled["text"] == nil)
        precondition(store.webLink(for: shadow.key)?.address.absoluteString == shadowAddress)
        granted.stop()
        precondition(readQuote(granted, grantedParent) == nil)
        print("Web card checks passed: exact quoted address, separate link permission, no list exposure, and recall revocation.")
    }

    private static func ids(_ service: LocalMCPService) -> ([String: String], String) {
        let thread = (call(service, "wechat_threads", [:])!["items"] as! [[String: Any]])[0]["id"] as! String
        let history = call(service, "wechat_messages", ["threadId": thread])!
        let rows = history["items"] as! [[String: Any]]
        return (Dictionary(uniqueKeysWithValues: rows.map {
            let record = $0["record"] as! [String: Any]
            return (record["body"] as! String, record["id"] as! String)
        }), String(decoding: try! JSONSerialization.data(withJSONObject: history, options: [.withoutEscapingSlashes]), as: UTF8.self))
    }

    private static func call(_ service: LocalMCPService, _ name: String, _ args: [String: Any]) -> [String: Any]? {
        var input = args
        input["accountId"] = "iphone"
        let reply = service.respond(to: try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": input],
        ]))
        guard reply.status == 200, let body = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let result = body["result"] as? [String: Any], result["isError"] as? Bool != true,
              let blocks = result["content"] as? [[String: Any]], let text = blocks.first?["text"] as? String
        else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
}
