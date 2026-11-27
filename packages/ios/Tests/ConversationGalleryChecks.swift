import Foundation

private final class GalleryDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor @main
private enum ConversationGalleryChecks {
    static func main() async {
        let disk = GalleryDisk()
        let store = DemoStore(liveAccount: "fixture_owner", disk: disk)
        let thread = "fixture_peer", other = "fixture_other"
        let evidence = Data([0x30])
        var image = row("1101", thread, at: 10)
        image.attachedImage = .init(variants: [.standard], protectedPacket: evidence)
        var video = row("1102", thread, at: 20, body: "视频")
        video.attachedVideo = .init(seconds: 12, copies: [.init(kind: .standard, byteCount: 3048)],
                                    protectedPacket: evidence)
        var channel = row("1103", thread, at: 30, body: "链接卡片")
        channel.attachedLink = .init(kind: .channels, title: nil, summary: "fixture post", url: nil,
                                    source: nil, durationSeconds: 19, channelsPacket: evidence)
        var cover = row("1104", thread, at: 40, body: "链接卡片")
        cover.attachedLink = .init(kind: .channels, title: nil, summary: "cover only", url: nil, source: nil,
                                  durationSeconds: 19, hasChannelsCover: true, channelsCoverPacket: evidence)
        var foreign = row(image.id, other, at: 15)
        foreign.attachedImage = image.attachedImage
        var unsupported = row("1105", thread, at: 50)
        unsupported.attachedImage = .init(variants: [], protectedPacket: nil)
        let plain = row("1106", thread, at: 12)

        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false,
                  messages: [video, foreign, channel, cover, image, unsupported, plain], deferred: [])
        }
        precondition(store.snapshot.cursor == [1], "fixture page was not validated")
        let entries = store.conversationGallery(in: thread, allowChannels: true)
        precondition(entries.map(\.key) == [image.key, video.key, channel.key])
        precondition(entries.map(\.kind) == [.image, .video, .channels])
        precondition(store.conversationGallery(in: thread, allowChannels: false).map(\.key) == [image.key, video.key])
        precondition(store.conversationGallery(in: other, allowChannels: true).map(\.key) == [foreign.key])
        precondition(store.conversationGalleryEntry(for: foreign.key, in: thread, allowChannels: true) == nil)
        precondition(store.conversationGalleryEntry(for: channel.key, in: thread, allowChannels: false) == nil)
        precondition(store.conversationGalleryEntry(for: channel.key, in: thread, allowChannels: true) == entries.last)
        let unread = store.unread(in: thread)
        precondition(unread > 0)
        _ = store.conversationGallery(in: thread, allowChannels: true)
        precondition(store.unread(in: thread) == unread)
        let local = ChatMessage(id: "local-pending", threadID: thread, body: "视频",
                                outgoing: true, timestamp: 17, attachedVideo: video.attachedVideo)
        precondition(ConversationMediaEntry(row: local, thread: thread, recalled: [], allowChannels: true) == nil)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [video.serviceKey])
        }
        precondition(store.conversationGalleryEntry(for: video.key, in: thread, allowChannels: true) == nil)
        precondition(store.conversationGallery(in: thread, allowChannels: true).map(\.key) == [image.key, channel.key])
        precondition(store.searchAnchor(channel.key, in: thread, history: store.history(thread)) == channel.key)
        let anotherAccount = DemoStore(liveAccount: "different_owner", disk: disk)
        precondition(anotherAccount.conversationGallery(in: thread, allowChannels: true).isEmpty)
        precondition(anotherAccount.conversationGalleryEntry(for: image.key, in: thread, allowChannels: true) == nil)

        precondition(ConversationMediaEntry.swipe(horizontal: -48, vertical: 32) == .next)
        precondition(ConversationMediaEntry.swipe(horizontal: 72, vertical: -15) == .previous)
        precondition(ConversationMediaEntry.swipe(horizontal: 47, vertical: 0) == nil)
        precondition(ConversationMediaEntry.swipe(horizontal: 80, vertical: 70) == nil)
        print("Conversation gallery checks passed: chronological scope, eligible media, recalls, unread isolation, and swipe direction.")
    }

    private static func row(_ id: String, _ thread: String, at timestamp: TimeInterval, body: String = "fixture") -> ChatMessage {
        .init(id: id, threadID: thread, body: body, outgoing: false, timestamp: timestamp)
    }
}
