import CryptoKit
import Foundation

private final class LinkFixtureDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum LocalChatLinkChecks {
    static func main() async {
        let account = "fixture_account", peer = "fixture_peer", room = "fixture_room@chatroom"
        let store = DemoStore(liveAccount: account, disk: LinkFixtureDisk())
        let key = SymmetricKey(size: .bits256)
        func target(_ kind: LocalChatDestination.Kind, _ thread: String, _ id: String? = nil,
                    account idAccount: String = account) -> LocalChatDestination {
            .init(account: idAccount, thread: thread, kind: kind, messageID: id)
        }
        let text = ChatMessage(id: "1001", threadID: peer, body: "private fixture", outgoing: false, timestamp: 100)
        var picture = ChatMessage(id: text.id, threadID: room, body: "图片", outgoing: false, timestamp: 110)
        picture.attachedImage = .init(variants: [.standard], protectedPacket: Data([1, 2, 3]))
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [text, picture], deferred: [])
        }
        let unread = store.unreadCount, snapshot = store.snapshot
        for destination in [target(.conversation, peer), target(.message, peer, text.id), target(.media, room, picture.id)] {
            let link = LocalChatLink.seal(destination, key: key)!
            let url = link.url.absoluteString
            precondition(!url.contains(account) && !url.contains(peer) && !url.contains(text.body))
            precondition(LocalChatLink(link.url)?.open(key: key) == destination)
            precondition(LocalChatLink(pasted: "  \n\(url)\t")?.open(key: key) == destination)
            precondition(LocalChatLink(pasted: "prefix " + url) == nil)
            precondition(LocalChatLink(pasted: url + "\n" + url) == nil)
            precondition(link.open(key: .init(size: .bits256)) == nil)
            precondition(destination.resolve(in: store)?.id == destination.thread)
            precondition(LocalChatLink.seal(destination, key: key) != link)
            for invalid in [url + "?x=1", url + "#extra", url + "/x", url + "=",
                            url.replacingOccurrences(of: "link/", with: "other/"),
                            url.replacingOccurrences(of: "v1/", with: "v2/")] {
                precondition(LocalChatLink(URL(string: invalid)!) == nil)
            }
            let start = "xiaomei-local://link/v1/"
            let token = url.dropFirst(start.count)
            let tampered = start + (token.first == "A" ? "B" : "A") + token.dropFirst()
            precondition(LocalChatLink(URL(string: tampered)!)?.open(key: key) == nil)
        }
        precondition(store.unreadCount == unread && store.snapshot == snapshot)
        let oversize = "xiaomei-local://link/v1/" + String(repeating: "A", count: 2049)
        precondition(LocalChatLink(URL(string: oversize)!) == nil)
        precondition(target(.message, peer, text.id, account: "other_owner").resolve(in: store) == nil)
        precondition(target(.media, peer, picture.id).resolve(in: store) == nil)
        precondition(target(.message, "fixture_elsewhere", text.id).resolve(in: store) == nil)
        precondition(LocalChatLink.seal(target(.message, peer, "local-queued"), key: key) == nil)
        precondition(LocalChatLink.seal(target(.conversation, peer, text.id), key: key) == nil)
        let offline = DemoStore(source: FixturePacketSource(), disk: LinkFixtureDisk())
        precondition(target(.conversation, "demo_lin", account: "demo_self").resolve(in: offline) == nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [text.key])
        }
        precondition(target(.message, peer, text.id).resolve(in: store) == nil)
        precondition(target(.media, room, picture.id).resolve(in: store)?.id == room)
        print("Local chat links passed: strict URL, ciphertext and tamper rejection, exact scope and recall, no unread mutation.")
    }
}
