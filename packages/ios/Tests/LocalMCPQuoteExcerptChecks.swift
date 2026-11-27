import Foundation

private final class QuoteFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum LocalMCPQuoteExcerptChecks {
    static func main() async {
        let account = "fixture_self", chat = "fixture_chat", other = "not_granted"
        let disk = QuoteFixtureDisk()
        let store = DemoStore(liveAccount: account, disk: disk)
        let target = ChatMessage(id: "10", threadID: chat, body: "图片", outgoing: false, timestamp: 1,
                                 attachedImage: .init(variants: [.thumbnail], protectedPacket: Data([1, 4])))
        let existing = ChatMessage(id: "11", threadID: chat, body: "Image reply", outgoing: false, timestamp: 5,
                                   quoteServerID: "10")
        let absent = ChatMessage(id: "12", threadID: chat, body: "Independent quote", outgoing: false, timestamp: 4,
                                 quoteServerID: "30", embeddedQuote: .init(kind: .text, text: "Parent-carried excerpt", truncated: false))
        let unrelated = ChatMessage(id: "30", threadID: other, body: "Private foreign original", outgoing: false, timestamp: 2)
        let long = ChatMessage(id: "13", threadID: chat, body: "Long quote", outgoing: false, timestamp: 3,
                               quoteServerID: "50", embeddedQuote: .init(kind: .text,
                                   text: String(repeating: "界", count: 250), truncated: false))
        let bare = ChatMessage(id: "14", threadID: chat, body: "Legacy reply", outgoing: false, timestamp: 2,
                               quoteServerID: "10")
        let imageOnly = ChatMessage(id: "15", threadID: chat, body: "Image attached only to reply", outgoing: false, timestamp: 6,
                                    quoteServerID: "51", embeddedQuote: .init(kind: .image, text: nil, truncated: false,
                                        image: .init(variants: [.thumbnail], protectedPacket: Data([17, 8, 6]))))
        let stickerOnly = ChatMessage(id: "16", threadID: chat, body: "Sticker in reply", outgoing: false, timestamp: 7,
                                      quoteServerID: "52", embeddedQuote: .init(kind: .sticker, text: nil, truncated: false,
                                          sticker: .init(digest: String(repeating: "a", count: 32), protectedPacket: Data([99, 2]))))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false,
                  messages: [target, existing, absent, unrelated, long, bare, imageOnly, stickerOnly], deferred: [])
        }
        let queue = LocalMCPRequests(permitted: { true }), vault = LocalMCPAttachmentDownloads(permitted: { true })
        guard let service = LocalMCPService(store: store, threads: [chat], summaries: nil, requests: queue,
                                            downloads: vault, permitted: { true })
        else { preconditionFailure("fixture was not admitted") }
        let thread = (call(service, "wechat_threads", [:])!["items"] as! [[String: Any]])[0]["id"] as! String
        let rows = call(service, "wechat_messages", ["threadId": thread])!["items"] as! [[String: Any]]
        let byName = Dictionary(uniqueKeysWithValues: rows.map {
            let record = $0["record"] as! [String: Any]
            return (record["body"] as! String, record["id"] as! String)
        })
        let imageParent = byName["Image reply"]!, imageID = byName["图片"]!
        let embedded = byName["Independent quote"]!, longID = byName["Long quote"]!, legacy = byName["Legacy reply"]!
        let embeddedImage = byName["Image attached only to reply"]!, embeddedSticker = byName["Sticker in reply"]!
        func lookup(_ id: String) -> [String: Any] {
            call(service, "wechat_media", ["messageId": id, "quote": true])!
        }
        func quote(_ reply: [String: Any]) -> [String: Any] { reply["quote"] as! [String: Any] }
        let old = lookup(legacy)
        precondition(old["state"] as? String == "retained" && quote(old)["originalMessageId"] as? String == imageID)
        precondition(quote(old)["text"] == nil)
        let independent = lookup(embedded)
        precondition(independent["state"] as? String == "embedded" && independent["originalMedia"] == nil)
        precondition(quote(independent)["text"] as? String == "Parent-carried excerpt")
        precondition(quote(independent)["originalMessageId"] == nil && byName["Private foreign original"] == nil)
        precondition(store.preview(for: absent) == .embedded(absent.embeddedQuote!, localID: nil))
        let limited = quote(lookup(longID))
        precondition(limited["textTruncated"] as? Bool == true && (limited["text"] as? String)?.utf8.count == 639)
        precondition(call(service, "wechat_media", ["messageId": embedded, "quote": true, "download": true]) == nil)
        precondition(lookup(imageID)["state"] as? String == "not_quote")
        precondition(quote(lookup(embeddedImage))["embeddedVariants"] as? [String] == ["thumbnail"])
        precondition(quote(lookup(embeddedImage))["originalMessageId"] == nil && lookup(embeddedImage)["originalMedia"] == nil)
        precondition(quote(lookup(embeddedSticker))["embeddedVariants"] as? [String] == ["sticker"])
        let proposal: [String: Any] = ["messageId": embeddedImage, "quote": true, "download": true,
                                      "variant": "thumbnail", "idempotencyKey": "image-one"]
        var notQuoted = proposal
        notQuoted["quote"] = nil
        precondition(call(service, "wechat_media", notQuoted) == nil)
        precondition(call(service, "wechat_media", proposal.merging(["variant": "originalImage"]) { _, new in new }) == nil)
        let staged = call(service, "wechat_media", proposal)!
        let quoteRequest = UUID(uuidString: staged["requestId"] as! String)!
        precondition(staged["status"] as? String == "awaiting_confirmation" && vault.item(quoteRequest) == nil)
        guard let action = queue.begin(quoteRequest), case .downloadAttachment(let selected) = action.payload
        else { preconditionFailure("missing reviewed quote media") }
        precondition(selected.isQuoted && selected.key == imageOnly.key && selected.quoteTarget == imageOnly.quoteKey)
        let verified = try! LocalMCPDownloadAsset(bytes: Data([1, 2, 3]), name: "fixture.jpg", mime: "image/jpeg")
        precondition(vault.install(verified, for: selected, request: quoteRequest))
        queue.finish(quoteRequest, as: .attachmentReady)
        let transfer = ["messageId": embeddedImage, "transferId": quoteRequest.uuidString]
        precondition(call(service, "wechat_media", transfer)?["source"] as? String == "embedded_quote")

        var enriched = existing
        enriched.embeddedQuote = .init(kind: .image, text: nil, truncated: false)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [enriched], deferred: [])
        }
        let newer = lookup(imageParent)
        let media = newer["originalMedia"] as! [String: Any]
        precondition(newer["state"] as? String == "embedded" && quote(newer)["kind"] as? String == "image")
        precondition(quote(newer)["originalMessageId"] as? String == imageID && media["state"] as? String == "offered")
        precondition(quote(call(service, "wechat_message", ["messageId": imageParent])!)["kind"] as? String == "image")
        precondition(store.preview(for: enriched) == .embedded(enriched.embeddedQuote!, localID: "10"))

        let absentKey = MessageKey(threadID: chat, serverOrLocalID: "30")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [enriched, absent, imageOnly], deferred: [],
                  recalls: [target.key, absentKey, imageOnly.quoteKey!])
        }
        for id in [imageParent, embedded, legacy, embeddedImage] {
            let redacted = lookup(id)
            precondition(redacted["state"] as? String == "recalled" && redacted["originalMedia"] == nil)
            precondition(quote(redacted)["originalMessageId"] == nil && quote(redacted)["text"] == nil)
            precondition(quote(redacted)["embeddedVariants"] == nil)
        }
        precondition(call(service, "wechat_media", transfer) == nil && vault.item(quoteRequest) == nil)
        let saved = DemoStore(liveAccount: account, disk: disk)
        precondition(saved.history(chat).first(where: { $0.key == absent.key })?.embeddedQuote == nil &&
            saved.history(chat).first(where: { $0.key == existing.key })?.embeddedQuote == nil)
        precondition(saved.history(other).first?.body == unrelated.body)
        precondition(saved.preview(for: absent) == .recalled)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [4], hasMore: false, messages: [], deferred: [], quoteBlockedThreads: [chat])
        }
        let blocked = lookup(longID)
        precondition(blocked["state"] as? String == "unverified" && quote(blocked)["text"] == nil)
        service.stop()
        precondition(call(service, "wechat_media", ["messageId": embedded, "quote": true]) == nil)
        print("MCP quote checks passed: paired parent source, exact media variants, phone approval, replay and recall revocation.")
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
