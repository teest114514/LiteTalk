import Foundation

private final class DisplayDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor @main
private enum ChatDisplayChecks {
    static func main() async throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let local = TimeZone(secondsFromGMT: 8 * 3_600)!
        let moment = Date(timeIntervalSince1970: 16 * 3_600 + 4 * 60 + 7)
        precondition(moment.formatted(ConversationTimestamp.style(in: utc)) == "1970-01-01 16:04:07")
        precondition(moment.formatted(ConversationTimestamp.style(in: local)) == "1970-01-02 00:04:07")
        let catalog = URL(fileURLWithPath: CommandLine.arguments[1])
        let emoji = WeChatEmojiDisplay(data: try Data(contentsOf: catalog))
        let raw = "🧪 你好 [微笑][Smile] /::) [不存在]"
        precondition(emoji.render(raw) == "🧪 你好 🙂🙂 🙂 [不存在]")
        let protected = "HTTPS://example.invalid/[Smile]?q=/::) www.example.invalid/[微笑]"
        precondition(emoji.render(protected + " [Smile]") == protected + " 🙂")
        precondition(WeChatEmojiDisplay(data: Data()).render(raw) == raw)

        let staticCard = card(name: "温室 + A&B#1", address: "北门?source=fixture")
        let search = SharedLocationAction.search
        let pin = SharedLocationAction.pin
        let apple = URLComponents(url: search.url(staticCard, provider: .apple)!, resolvingAgainstBaseURL: false)!
        precondition(apple.scheme == "https" && apple.host == "maps.apple.com" && apple.path == "/search")
        precondition(apple.queryItems == [.init(name: "query", value: "温室 + A&B#1, 北门?source=fixture")])
        precondition(apple.fragment == nil && apple.percentEncodedQuery!.contains("%2B"))
        let coordinate = URLComponents(url: pin.url(staticCard, provider: .apple)!, resolvingAgainstBaseURL: false)!
        precondition(coordinate.path == "/place" && coordinate.queryItems == [.init(name: "coordinate", value: "31.2,-121.4")])
        let google = URLComponents(url: pin.url(staticCard, provider: .google)!, resolvingAgainstBaseURL: false)!
        precondition(google.host == "www.google.com" && google.path == "/maps/search/")
        precondition(google.queryItems == [.init(name: "api", value: "1"), .init(name: "query", value: "31.2, -121.4")])
        precondition(google.percentEncodedQuery!.contains("%2C") && google.fragment == nil)
        precondition(SharedLocationAction.coordinates(staticCard) == "31.2, -121.4")
        precondition(search.value(card(name: "温室", address: " 温室 ")) == "温室")
        precondition(search.url(card(name: nil, address: nil), provider: .apple) == nil)
        precondition(search.url(card(name: String(repeating: "地", count: 1024), address: nil), provider: .apple) == nil)
        precondition(pin.url(card(name: "温室", address: nil, latitude: .infinity), provider: .google) == nil)
        precondition(search.url(card(name: "先\n后", address: nil), provider: .google) == nil)

        let inbox = DemoStore(liveAccount: "fixture_owner", disk: DisplayDisk())
        let text = ChatMessage(id: "1001", threadID: "fixture_peer", body: raw, outgoing: false, timestamp: 100)
        let location = ChatMessage(id: "1002", threadID: text.threadID, body: "位置", outgoing: false, timestamp: 101,
                                   attachedLocation: staticCard)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [text, location], deferred: [])
        }
        precondition(inbox.currentCopyableChatText(for: text.key) == raw)
        precondition(inbox.quoteOriginal(text.key)?.body == raw)
        precondition(inbox.conversationListing("[Smile]", categories: [], messageLimit: 1).messageHits.first?.id == text.key)
        precondition(inbox.currentCopyableChatText(for: location.key) == nil)
        precondition(inbox.staticLocation(for: location.key) == staticCard)
        precondition(inbox.staticLocation(for: .init(threadID: "another", serverOrLocalID: location.id)) == nil)
        await inbox.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [text.key, location.key])
        }
        precondition(inbox.currentCopyableChatText(for: text.key) == nil)
        precondition(inbox.staticLocation(for: location.key) == nil)
        print("Chat display checks passed: shared emoji mapping, raw text and URL preservation, fixed map routes, and recall fences.")
    }

    private static func card(name: String?, address: String?, latitude: Double = 31.2) -> StaticLocationCard {
        .init(latitude: latitude, longitude: -121.4, name: name, address: address, scale: nil,
              mapType: nil, poiId: "private-source-fixture", coordinateSystem: "unknown")
    }
}
